#!/usr/bin/env python3
"""Verify an isolated, relocated release bundle with temporary synthetic MP3s.

A full developer ffmpeg generates fixtures. Only bundled tools process them.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import pathlib
import plistlib
import re
import shutil
import subprocess
import tarfile
import tempfile

MACHO = {b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca"}


def check(condition: bool, message: str) -> None:
    if not condition:
        raise RuntimeError(message)


def expand_library_path(
    value: str, loader: pathlib.Path, executable_directory: pathlib.Path
) -> pathlib.Path:
    if value.startswith("@loader_path/"):
        return loader.parent / value.removeprefix("@loader_path/")
    if value.startswith("@executable_path/"):
        return executable_directory / value.removeprefix("@executable_path/")
    return pathlib.Path(value)


def inspect_bundle(app: pathlib.Path) -> None:
    with (app / "Contents/Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    check(info.get("LUFSpotSelfContained") is True, "Not a self-contained release bundle")
    minimum = tuple(map(int, info["LSMinimumSystemVersion"].split(".")))
    private_home = str(pathlib.Path.home()).encode()
    for path in app.rglob("*"):
        if path.is_symlink():
            check(
                path.resolve().is_relative_to(app.resolve()) and path.exists(),
                f"Bundle symlink escapes or is broken: {path.relative_to(app)}",
            )
        if not path.is_file() or path.is_symlink():
            continue
        with path.open("rb") as stream:
            binary = stream.read(4) in MACHO
            stream.seek(0)
            check(
                private_home not in stream.read(),
                f"Builder's home path is embedded in {path.relative_to(app)}",
            )
        if not binary:
            continue
        architectures = subprocess.check_output(
            ["/usr/bin/lipo", "-archs", str(path)], text=True
        ).strip()
        check(architectures == "arm64", f"Unexpected architecture in {path.name}: {architectures}")
        versions = subprocess.check_output(["/usr/bin/vtool", "-show-build", str(path)], text=True)
        for version in re.findall(r"minos\s+(\S+)", versions):
            check(
                tuple(map(int, version.split("."))) <= minimum,
                f"{path.name} requires macOS {version}, above the app's deployment target",
            )
        links = subprocess.check_output(["/usr/bin/otool", "-L", str(path)], text=True)
        identifiers = subprocess.check_output(
            ["/usr/bin/otool", "-D", str(path)], text=True
        ).splitlines()[1:]
        commands = subprocess.check_output(["/usr/bin/otool", "-l", str(path)], text=True)
        executable_directory = app / "Contents/MacOS"
        if path.is_relative_to(app / "Contents/Frameworks/Python.framework"):
            executable_directory = app / "Contents/Frameworks/Python.framework/Versions/Current/bin"

        search_paths = [
            expand_library_path(value, path, executable_directory)
            for value in re.findall(r"cmd LC_RPATH\s+cmdsize \d+\s+path (.*?) \(offset", commands)
        ]
        check(
            all(directory.resolve().is_relative_to(app.resolve()) for directory in search_paths),
            f"External library search path in {path.name}",
        )
        for line in links.splitlines()[1:]:
            library = line.strip().split(" (", 1)[0]
            if library in identifiers:
                continue  # A dylib's own install name is not a dependency.
            if library.startswith(("/usr/lib/", "/System/Library/")):
                continue
            if library.startswith(("@loader_path/", "@executable_path/")):
                target = expand_library_path(library, path, executable_directory)
                check(
                    target.exists() and target.resolve().is_relative_to(app.resolve()),
                    f"Unresolved bundle library: {library}",
                )
            elif library.startswith("@rpath/"):
                candidates = [
                    directory / library.removeprefix("@rpath/") for directory in search_paths
                ]
                check(
                    any(
                        target.exists() and target.resolve().is_relative_to(app.resolve())
                        for target in candidates
                    ),
                    f"Unresolved bundle library: {library}",
                )
            else:
                raise RuntimeError(f"External or unresolved library in {path.name}: {library}")
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(app)], check=True)
    check(not list(app.rglob("*.pyc")), "Bundle contains generated Python bytecode")
    inspect_licenses(app / "Contents/Resources/Licenses")


def inspect_licenses(notices: pathlib.Path) -> None:
    for name in (
        "Mutagen.txt",
        "mp3rgain.txt",
        "GPL-3.0.txt",
        "LUFSpot-MIT.txt",
        "README.txt",
        "FFmpeg/LICENSE.md",
        "FFmpeg/COPYING.LGPLv2.1",
        "FFmpeg/JPEG.txt",
        "Python/PYTHON.json",
    ):
        path = notices / name
        check(path.is_file() and path.stat().st_size > 0, f"Missing or empty license: {name}")
    for name in ("Python", "Rust-crates"):
        check(
            any(
                path.is_file()
                and path.stat().st_size > 0
                and path.name.upper().startswith(("LICENSE", "COPYING", "NOTICE"))
                for path in (notices / name).rglob("*")
            ),
            f"Missing license inventory: {name}",
        )


def inspect_sources(app: pathlib.Path, archive: pathlib.Path) -> None:
    """Check the anonymous companion's source/runtime match and pinned archives."""
    contents = app / "Contents"
    lock_bytes = (contents / "Resources/release-dependencies.json").read_bytes()
    lock = json.loads(lock_bytes)
    with tarfile.open(archive) as tar:
        members = tar.getmembers()
        names = {member.name for member in members}
        check(len(names) == len(members), "Source companion contains duplicate entries")
        for member in members:
            path = pathlib.PurePosixPath(member.name)
            check(
                not path.is_absolute() and ".." not in path.parts and "\\" not in member.name,
                "Source companion contains an unsafe path",
            )
            check(
                member.isfile() or member.isdir(),
                "Source companion contains a link or special file",
            )
            check(
                (member.uid, member.gid, member.uname, member.gname, member.mtime)
                == (0, 0, "", "", 0),
                "Source companion contains builder identity or timestamps",
            )

        def content(name: str) -> bytes:
            check(name in names, f"Source companion is missing {name}")
            stream = tar.extractfile(name)
            if stream is None:
                raise RuntimeError(f"Cannot read source entry: {name}")
            with stream:
                return stream.read()

        check(
            content("LUFSpot/app/release-dependencies.json") == lock_bytes,
            "Source companion dependency manifest does not match the app",
        )
        for name in ("lufspot_core.py", "lufspot_worker.py"):
            check(
                content(f"LUFSpot/backend/{name}")
                == (contents / "Resources/lufspot" / name).read_bytes(),
                f"Source companion does not match bundled {name}",
            )
        for name in (
            "LUFSpot/app/build_release.py",
            "LUFSpot/app/build_app.sh",
            "LUFSpot/app/main.m",
            "LUFSpot/tools/verify_release.py",
            "LUFSpot/Makefile",
            "README.txt",
            "Licenses/README.txt",
            "ffmpeg-configure.json",
        ):
            check(bool(content(name)), f"Empty source companion entry: {name}")
        for name, component in (
            ("mutagen.tar.gz", "mutagen"),
            ("ffmpeg.tar.xz", "ffmpeg"),
            ("mp3rgain.tar.gz", "mp3rgain"),
        ):
            check(
                hashlib.sha256(content(name)).hexdigest() == lock[component]["source"]["sha256"],
                f"Source companion dependency checksum mismatch: {component}",
            )
        check(
            any(name.startswith("Rust-crates/") and name.endswith(".crate") for name in names),
            "Source companion is missing Rust dependency source",
        )


def verify(original: pathlib.Path, sources: pathlib.Path | None = None) -> None:
    generator = shutil.which("ffmpeg")
    if generator is None:
        raise RuntimeError("Installed ffmpeg is required to generate verification fixtures")
    with tempfile.TemporaryDirectory(
        prefix="lufspot-release-check-", dir="/private/tmp"
    ) as temporary:
        root = pathlib.Path(temporary)
        app = root / "Moved app with spaces/LUFSpot.app"
        shutil.copytree(original, app, symlinks=True)
        inspect_bundle(app)
        if sources is not None:
            inspect_sources(app, sources)
        contents = app / "Contents"
        executable = contents / "MacOS/LUFSpot"
        python = contents / "Frameworks/Python.framework/Versions/Current/bin/python3"
        worker = contents / "Resources/lufspot/lufspot_worker.py"
        tools = contents / "MacOS/tools"
        # Hostile inherited Python settings must not affect a release process.
        env = {
            "HOME": str(root),
            "TMPDIR": str(root),
            "PATH": "/usr/bin:/bin",
            "LANG": "en_US.UTF-8",
            "PYTHONHOME": "/nonexistent-python",
            "PYTHONPATH": "/nonexistent-modules",
            "LUFSPOT_BUNDLED_RUNTIME": "1",
        }
        lock = json.loads((contents / "Resources/release-dependencies.json").read_text())
        versions_script = (
            "import sys,json; sys.path.insert(0,sys.argv[1]); import mutagen; "
            "print(json.dumps({'python':'.'.join(map(str,sys.version_info[:3])),'mutagen':mutagen.version_string}))"
        )
        versions = json.loads(
            subprocess.check_output(
                [str(python), "-I", "-B", "-c", versions_script, str(worker.parent / "vendor")],
                env=env,
                text=True,
            )
        )
        check(
            versions
            == {"python": lock["python"]["version"], "mutagen": lock["mutagen"]["version"]},
            f"Bundled Python or Mutagen version differs from release-dependencies.json: {versions}",
        )
        for name, component, flag in (
            ("ffmpeg", "ffmpeg", "-version"),
            ("ffprobe", "ffmpeg", "-version"),
            ("mp3rgain", "mp3rgain", "--version"),
        ):
            version = subprocess.check_output(
                [str(tools / name), flag], env=env, text=True, stderr=subprocess.STDOUT
            )
            check(
                re.search(r"\bversion " + re.escape(lock[component]["version"]) + r"\b", version)
                is not None,
                f"Bundled {name} version differs from release-dependencies.json",
            )
        native = subprocess.run(
            [str(executable), "--lufspot-verify-bundle"],
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )
        check(native.returncode == 0, f"Native dependency check failed: {native.stderr}")
        # Installed tools remain available on this Mac, but must never rescue a broken bundle.
        for missing in (python, tools / "ffprobe"):
            hidden = missing.with_name(missing.name + ".hidden")
            missing.rename(hidden)
            try:
                failed = subprocess.run(
                    [str(executable), "--lufspot-verify-bundle"],
                    env=env,
                    capture_output=True,
                    text=True,
                    timeout=30,
                )
                check(
                    failed.returncode != 0,
                    f"Missing {missing.name} silently used a host dependency",
                )
            finally:
                hidden.rename(missing)

        inputs = root / "Synthetic inputs"
        inputs.mkdir()
        for name, rate, channels, quality in (
            ("mono.mp3", 44100, 1, ["-b:a", "192k"]),
            ("stereo.mp3", 48000, 2, ["-b:a", "192k"]),
            ("vbr.mp3", 44100, 2, ["-q:a", "2"]),
        ):
            subprocess.run(
                [
                    generator,
                    "-v",
                    "error",
                    "-y",
                    "-f",
                    "lavfi",
                    "-i",
                    f"sine=frequency=997:sample_rate={rate}:duration=3",
                    "-ac",
                    str(channels),
                    "-af",
                    "volume=0.5",
                    "-c:a",
                    "libmp3lame",
                    *quality,
                    str(inputs / name),
                ],
                check=True,
            )
        for extension in ("png", "jpg"):
            subprocess.run(
                [
                    generator,
                    "-v",
                    "error",
                    "-y",
                    "-f",
                    "lavfi",
                    "-i",
                    "color=blue:size=32x32",
                    "-frames:v",
                    "1",
                    "-update",
                    "1",
                    str(inputs / f"cover.{extension}"),
                ],
                check=True,
            )
            shutil.copyfile(inputs / "stereo.mp3", inputs / f"cover-{extension}.mp3")
        # ffprobe reports ReplayGain tags as extra stream data.
        shutil.copyfile(inputs / "stereo.mp3", inputs / "replaygain.mp3")
        fixture_setup = """
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from mutagen.id3 import ID3, APIC, TIT2, TXXX
folder = Path(sys.argv[2])
for ext, mime in (("png", "image/png"), ("jpg", "image/jpeg")):
    tags = ID3(folder / f"cover-{ext}.mp3")
    tags.add(TIT2(encoding=3, text=["Synthetic test title"]))
    tags.add(APIC(encoding=3, mime=mime, type=3, desc="Cover", data=(folder / f"cover.{ext}").read_bytes()))
    tags.save()
tags = ID3(folder / "replaygain.mp3")
tags.add(TXXX(encoding=3, desc="replaygain_track_gain", text=["-3.00 dB"]))
tags.add(TXXX(encoding=3, desc="replaygain_track_peak", text=["0.500000"]))
tags.save()
"""
        subprocess.run(
            [
                str(python),
                "-I",
                "-B",
                "-c",
                fixture_setup,
                str(worker.parent / "vendor"),
                str(inputs),
            ],
            env=env,
            check=True,
        )
        files = sorted(inputs.glob("*.mp3"))

        def file_hashes() -> dict[pathlib.Path, str]:
            return {p: hashlib.sha256(p.read_bytes()).hexdigest() for p in files}

        def request(operation: str, paths: list[pathlib.Path]) -> list[dict]:
            payload = {
                "protocol_version": 5,
                "operation": operation,
                "paths": [str(p) for p in paths],
            }
            result = subprocess.run(
                [str(python), "-I", "-B", str(worker)],
                env=env,
                cwd=root,
                input=json.dumps(payload),
                capture_output=True,
                text=True,
                timeout=90,
            )
            events = [json.loads(line) for line in result.stdout.splitlines()]
            check(result.returncode in (0, 2), f"Worker failed: {result.stderr or events}")
            check(bool(events) and events[-1]["type"] == "result", "Missing terminal worker result")
            return events

        def result_rows(operation: str, paths: list[pathlib.Path]) -> list[dict]:
            events = request(operation, paths)
            return [event["row"] for event in events if event["type"] == "file_done"]

        originals = file_hashes()
        preview = result_rows("analyze", files)
        check(
            len(preview) == len(files) and all(row["status"] == "READY" for row in preview),
            f"Unexpected preview: {preview}",
        )
        check(file_hashes() == originals, "Analysis changed an input")
        rows = result_rows("normalize", files)
        check(
            len(rows) == len(files)
            and all(row["status"] == "NORMALIZED" and row["can_restore"] for row in rows),
            f"Normalization failed: {rows}",
        )
        normalized = file_hashes()
        check(
            all(normalized[path] != originals[path] for path in files),
            "Normalization left an input unreplaced",
        )
        repeat_rows = result_rows("normalize", files)
        check(
            len(repeat_rows) == len(files)
            and all(
                row["status"] in ("ALREADY_NORMAL", "ALREADY_CAP_NORMAL") for row in repeat_rows
            )
            and file_hashes() == normalized,
            "Already-normal tracks were rewritten",
        )
        restored = result_rows("restore", files)
        check(
            len(restored) == len(files) and all(row["status"] == "RESTORED" for row in restored),
            f"Restoring failed: {restored}",
        )
        check(file_hashes() == originals, "Restoring did not return the original files")
        damaged = inputs / "damaged.mp3"
        damaged.write_bytes(b"not an MP3")
        rejected = result_rows("normalize", [damaged])
        check([row["status"] for row in rejected] == ["FAILED"], "Damaged MP3 did not fail closed")
        check(damaged.read_bytes() == b"not an MP3", "A rejected MP3 was changed")
        check(not list(inputs.glob("*.lufspot_tmp")), "Temporary files were left behind")
        inspect_bundle(app)
        print(
            "Release verification passed: relocated startup, bundled-runtime isolation, "
            "missing-component rejection, six MP3s normalized in place and restored to their "
            "original bytes, no repeated rewrites, and damaged-file rejection."
        )


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "app", type=pathlib.Path, help="Path to the self-contained LUFSpot.app to verify"
    )
    parser.add_argument(
        "--sources", type=pathlib.Path, help="Matching source archive to verify"
    )
    args = parser.parse_args()
    try:
        verify(args.app.resolve(), args.sources.resolve() if args.sources else None)
    except (
        OSError,
        RuntimeError,
        ValueError,
        KeyError,
        TypeError,
        tarfile.TarError,
        plistlib.InvalidFileException,
        subprocess.SubprocessError,
    ) as exc:
        parser.exit(1, f"Release verification failed: {exc}\n")


if __name__ == "__main__":
    main()
