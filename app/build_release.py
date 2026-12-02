#!/usr/bin/env python3
"""Build the local Apple Silicon bundle from checksum-pinned dependencies."""

from __future__ import annotations

import argparse
import concurrent.futures
import copy
import fcntl
import gzip
import hashlib
import json
import os
import pathlib
import platform
import plistlib
import re
import shutil
import subprocess
import tarfile
import tempfile
import urllib.request
import zipfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
MACHO = {b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca"}
FFMPEG_FLAGS = [
    "--prefix=/lufspot",
    "--cc=clang",
    "--arch=aarch64",
    "--target-os=darwin",
    "--extra-cflags=-mmacosx-version-min=14.0",
    "--extra-ldflags=-mmacosx-version-min=14.0",
    "--disable-autodetect",
    "--disable-everything",
    "--disable-network",
    "--disable-doc",
    "--disable-debug",
    "--disable-shared",
    "--enable-static",
    "--disable-avdevice",
    "--disable-swscale",
    "--enable-ffmpeg",
    "--enable-ffprobe",
    "--enable-avfilter",
    "--enable-swresample",
    "--enable-zlib",
    "--enable-decoder=mp3,mp3float,png,mjpeg",
    "--enable-parser=mpegaudio,png,mjpeg",
    "--enable-demuxer=mp3",
    "--enable-protocol=file,pipe",
    "--enable-filter=loudnorm,aresample,aformat,astats,anull,abuffer,abuffersink",
    "--enable-muxer=null,pcm_f32le",
    "--enable-encoder=pcm_s16le,pcm_f32le,wrapped_avframe",
    "--disable-gpl",
    "--disable-nonfree",
]


def digest(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def fetch(spec: dict, cache: pathlib.Path) -> pathlib.Path:
    """Verify cached files too; never execute or unpack an unchecked download."""
    expected = spec["sha256"]
    destination: pathlib.Path = cache / expected
    if not destination.exists():
        request = urllib.request.Request(spec["url"], headers={"User-Agent": "LUFSpot-local-build"})
        temporary = cache / (expected + ".part")
        try:
            with (
                urllib.request.urlopen(request, timeout=60) as response,
                temporary.open("wb") as stream,
            ):
                shutil.copyfileobj(response, stream)
            if digest(temporary) != expected:
                raise RuntimeError(f"Download checksum mismatch: {spec['url']}")
            temporary.replace(destination)
        finally:
            temporary.unlink(missing_ok=True)
    if destination.is_symlink() or digest(destination) != expected:
        raise RuntimeError(f"Invalid cached dependency; remove {destination} and retry")
    return destination


def relative_name(name: str) -> pathlib.PurePosixPath:
    path = pathlib.PurePosixPath(name)
    if path.is_absolute() or ".." in path.parts or "\\" in name:
        raise ValueError(f"Unsafe archive path: {name}")
    return path


def extract(archive: pathlib.Path, destination: pathlib.Path) -> None:
    with tarfile.open(archive) as tar:
        for member in tar.getmembers():
            relative_name(member.name)
            if member.isdev() or member.isfifo():
                raise ValueError(f"Unsupported archive entry: {member.name}")
            if member.issym() or member.islnk():
                target = (destination / member.name).parent / member.linkname
                if member.islnk():
                    target = destination / member.linkname
                if not target.resolve().is_relative_to(destination.resolve()):
                    raise ValueError(f"Archive link escapes extraction directory: {member.name}")
        if hasattr(tarfile, "data_filter"):
            tar.extractall(destination, filter="data")
        else:
            # Older Python 3.10 builds lack data_filter. Apply equivalent path
            # and permission restrictions at extraction time, after each link.
            for member in tar.getmembers():
                target = destination / member.name
                if not target.resolve().is_relative_to(destination.resolve()):
                    raise ValueError(f"Archive path escapes extraction directory: {member.name}")
                member = copy.copy(member)
                member.mode &= 0o755
                member.uid, member.gid = os.getuid(), os.getgid()
                member.uname = member.gname = ""
                tar.extract(member, destination)


def run(
    command: list[str], *, cwd: pathlib.Path | None = None, log: pathlib.Path | None = None
) -> None:
    if log:
        with log.open("wb") as stream:
            result = subprocess.run(command, cwd=cwd, stdout=stream, stderr=subprocess.STDOUT)
        if result.returncode:
            print(log.read_text(errors="replace")[-6000:])
            raise RuntimeError(f"Build command failed: {command[0]}")
    else:
        subprocess.run(command, cwd=cwd, check=True)


def python_minor(lock: dict) -> str:
    version = lock["python"]["version"]
    if not isinstance(version, str) or not re.fullmatch(r"3\.\d+\.\d+", version):
        raise ValueError("Release Python version must use the format 3.minor.patch, such as 3.13.7")
    return version.rsplit(".", 1)[0]


def prune_runtime(runtime: pathlib.Path, minor: str = "3.13") -> None:
    for name in ("include", "share", "lib/pkgconfig"):
        shutil.rmtree(runtime / name, ignore_errors=True)
    library = runtime / f"lib/python{minor}"
    unused = [library / n for n in ("test", "ensurepip", "idlelib", "tkinter", "turtledemo")]
    unused.extend((library / "site-packages").glob("pip*"))
    unused.extend(library.glob("config-*"))
    for pattern in ("itcl*", "thread*", "tcl*", "tk*", "libtcl*"):
        unused.extend((runtime / "lib").glob(pattern))
    unused.extend((library / "lib-dynload").glob("_tkinter*"))
    unused.append(library / "turtle.py")
    for path in unused:
        if path.is_dir():
            shutil.rmtree(path)
        elif path.exists() or path.is_symlink():
            path.unlink()
    for path in runtime.rglob("*.a"):
        path.unlink()
    for path in list(runtime.rglob("__pycache__")):
        shutil.rmtree(path)
    for path in runtime.rglob("*.pyc"):
        path.unlink()
    for path in (runtime / "bin").iterdir():
        if path.name not in (f"python{minor}", "python3"):
            path.unlink()


def python_licenses(archive: pathlib.Path, destination: pathlib.Path) -> None:
    destination.mkdir(parents=True)
    with tempfile.TemporaryDirectory(
        prefix="lufspot-python-licenses-", dir="/private/tmp"
    ) as temporary:
        # Extract only these known paths from the checksum-verified upstream archive.
        run(
            [
                "/usr/bin/tar",
                "-xf",
                str(archive),
                "-C",
                temporary,
                "python/licenses",
                "python/PYTHON.json",
            ]
        )
        source = pathlib.Path(temporary) / "python"
        licenses = list((source / "licenses").glob("*.txt"))
        if not licenses:
            raise RuntimeError("The Python distribution has no license inventory")
        for path in [*licenses, source / "PYTHON.json"]:
            shutil.copyfile(path, destination / path.name)


def rust_sources(
    source: pathlib.Path,
    python: pathlib.Path,
    cache: pathlib.Path,
    sources: pathlib.Path,
    licenses: pathlib.Path,
) -> None:
    # The bundled interpreter supplies tomllib even when building with Python 3.10.
    script = "import json,sys,tomllib; print(json.dumps(tomllib.load(open(sys.argv[1],'rb'))['package']))"
    packages = json.loads(
        subprocess.check_output(
            [str(python), "-I", "-B", "-c", script, str(source / "Cargo.lock")], text=True
        )
    )
    specs = [
        {
            "name": p["name"],
            "version": p["version"],
            "sha256": p["checksum"],
            "url": f"https://static.crates.io/crates/{p['name']}/{p['name']}-{p['version']}.crate",
        }
        for p in packages
        if p.get("source", "").startswith("registry+")
    ]
    sources.mkdir(parents=True)
    licenses.mkdir(parents=True)

    def collect(spec: dict) -> None:
        archive = fetch(spec, cache)
        name = f"{spec['name']}-{spec['version']}"
        shutil.copyfile(archive, sources / (name + ".crate"))
        with tarfile.open(archive) as tar:
            found = []
            for member in tar.getmembers():
                path = relative_name(member.name)
                if not member.isfile():
                    continue
                if path.name.upper().startswith(("LICENSE", "COPYING", "NOTICE")):
                    found.append(member)
            if not found:
                raise RuntimeError(f"License text missing in Rust dependency {name}")
            directory = licenses / name
            directory.mkdir()
            for member in found:
                output = directory / pathlib.PurePosixPath(member.name).relative_to(name)
                output.parent.mkdir(parents=True, exist_ok=True)
                content = tar.extractfile(member)
                if content is None:
                    raise RuntimeError(f"Cannot read license: {member.name}")
                with content:
                    output.write_bytes(content.read())

    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        list(pool.map(collect, specs))


def source_files(root: pathlib.Path) -> list[pathlib.Path]:
    """Explicit source allowlist; local audit reports and build products stay out."""
    names = [
        "README.md",
        "CHANGELOG.md",
        "AGENTS.md",
        "LICENSE",
        "Makefile",
        "pyproject.toml",
        "requirements-runtime.txt",
        "app/AppIcon.icon/Assets/Artwork.png",
        "setup.sh",
        "sample_report.csv",
        ".gitignore",
        "docs/PERFORMANCE.md",
        ".github/workflows/ci.yml",
    ]
    files = [root / n for n in names]
    for folder, suffixes in {
        "app": {".m", ".sh", ".py", ".json", ".svg"},
        "backend": {".py"},
        "tools": {".py"},
        "tests": {".py", ".m"},
    }.items():
        files.extend(
            p
            for p in (root / folder).rglob("*")
            if p.is_file() and p.suffix in suffixes and "__pycache__" not in p.parts
        )
    for file in files:
        if file.is_symlink() or not file.resolve().is_relative_to(root.resolve()):
            raise ValueError(f"Source file is not local and regular: {file.name}")
    return sorted(files)


def source_archive(directory: pathlib.Path, output: pathlib.Path) -> None:
    with (
        output.open("wb") as stream,
        gzip.GzipFile(fileobj=stream, mode="wb", mtime=0, filename="") as gz,
    ):
        with tarfile.open(fileobj=gz, mode="w") as tar:
            for path in sorted(directory.rglob("*")):
                info = tar.gettarinfo(str(path), str(path.relative_to(directory)))
                info.uid = info.gid = info.mtime = 0
                info.uname = info.gname = ""
                if path.is_file():
                    with path.open("rb") as content:
                        tar.addfile(info, content)
                else:
                    tar.addfile(info)


def sign(app: pathlib.Path) -> None:
    framework = app / "Contents/Frameworks/Python.framework"
    framework_binary = (framework / "Versions/Current/Python").resolve()
    for path in sorted(app.rglob("*")):
        if path.is_file() and not path.is_symlink():
            with path.open("rb") as stream:
                binary = stream.read(4) in MACHO
            if binary and path not in (app / "Contents/MacOS/LUFSpot", framework_binary):
                run(["codesign", "--force", "--sign", "-", "--timestamp=none", str(path)])
    run(["codesign", "--force", "--sign", "-", "--timestamp=none", str(framework)])
    run(["codesign", "--force", "--sign", "-", "--timestamp=none", str(app)])
    run(["codesign", "--verify", "--deep", "--strict", str(app)])


def publish_local(app: pathlib.Path, archive: pathlib.Path, dist: pathlib.Path) -> None:
    """Replace the verified app and source companion, retaining the previous pair on error."""
    names = ("LUFSpot.app", "LUFSpot-sources.tar.gz")
    if any((dist / name).is_symlink() for name in names):
        raise RuntimeError("Release output paths must not be symlinks")
    with tempfile.TemporaryDirectory(prefix=".release-", dir=dist) as temporary:
        staged = pathlib.Path(temporary)
        shutil.copytree(app, staged / names[0], symlinks=True)
        shutil.copyfile(archive, staged / names[1])
        installed = []
        saved = []
        try:
            for name in names:
                destination = dist / name
                if destination.exists():
                    destination.rename(staged / (name + ".previous"))
                    saved.append(name)
                (staged / name).replace(destination)
                installed.append(name)
        except BaseException:
            for name in reversed(installed):
                destination = dist / name
                if destination.is_dir():
                    shutil.rmtree(destination)
                else:
                    destination.unlink()
            for name in saved:
                (staged / (name + ".previous")).replace(dist / name)
            raise


def build(jobs: int) -> None:
    if platform.system() != "Darwin" or platform.machine() != "arm64":
        raise RuntimeError("The release build requires an Apple Silicon Mac")
    for tool in ("clang", "make", "ffmpeg", "codesign", "lipo"):
        if not shutil.which(tool):
            raise RuntimeError(f"Build tool missing: {tool}. See README.md build requirements.")
    cache = ROOT / "build/release-downloads"
    dist = ROOT / "dist"
    if (ROOT / "build").is_symlink() or dist.is_symlink():
        raise RuntimeError("Build and dist directories must not be symlinks")
    cache.mkdir(parents=True, exist_ok=True)
    dist.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="lufspot-release-", dir="/private/tmp") as temporary:
        work = pathlib.Path(temporary)
        app = work / "LUFSpot.app"
        sources = work / "Sources"
        sources.mkdir()
        snapshot = sources / "LUFSpot"
        for file in source_files(ROOT):
            target = snapshot / file.relative_to(ROOT)
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(file, target)
        lock_file = snapshot / "app/release-dependencies.json"
        lock = json.loads(lock_file.read_text())
        minor = python_minor(lock)
        if (lock["schema_version"], lock["architecture"], lock["minimum_macos"]) != (
            1,
            "arm64",
            "14.0",
        ):
            raise RuntimeError(
                "Release dependencies must use schema 1, arm64, and a macOS 14.0 minimum"
            )
        if (
            snapshot / "requirements-runtime.txt"
        ).read_text().strip() != f"mutagen=={lock['mutagen']['version']}":
            raise RuntimeError(
                "Mutagen versions differ in requirements-runtime.txt and app/release-dependencies.json"
            )
        print("Fetching and verifying pinned dependencies...", flush=True)
        downloaded = {
            name: {
                key: fetch(spec, cache)
                for key, spec in component.items()
                if isinstance(spec, dict) and "sha256" in spec
            }
            for name, component in lock.items()
            if isinstance(component, dict)
        }
        print("Building the native app...", flush=True)
        run(["bash", str(snapshot / "app/build_app.sh"), "--release-stage", str(app)])
        contents = app / "Contents"
        notices = contents / "Resources/Licenses"
        notices.mkdir(parents=True)
        framework = contents / "Frameworks/Python.framework"
        runtime = framework / f"Versions/{minor}"
        unpacked = work / "unpacked-python"
        unpacked.mkdir()
        extract(downloaded["python"]["runtime"], unpacked)
        runtime.parent.mkdir(parents=True)
        shutil.move(unpacked / "python", runtime)
        prune_runtime(runtime, minor)
        (runtime / f"lib/libpython{minor}.dylib").rename(runtime / "Python")
        (runtime / f"lib/libpython{minor}.dylib").symlink_to("../Python")
        (runtime / "Resources").mkdir()
        with (runtime / "Resources/Info.plist").open("wb") as stream:
            plistlib.dump(
                {
                    "CFBundleIdentifier": "com.lufspot.python",
                    "CFBundleExecutable": "Python",
                    "CFBundlePackageType": "FMWK",
                    "CFBundleVersion": lock["python"]["version"],
                },
                stream,
            )
        (framework / "Versions/Current").symlink_to(minor)
        (framework / "Python").symlink_to("Versions/Current/Python")
        (framework / "Resources").symlink_to("Versions/Current/Resources")
        python = runtime / f"bin/python{minor}"
        python_licenses(downloaded["python"]["metadata"], notices / "Python")

        vendor = contents / "Resources/lufspot/vendor"
        vendor.mkdir()
        with zipfile.ZipFile(downloaded["mutagen"]["wheel"]) as wheel:
            for name in wheel.namelist():
                relative_name(name)
                if name.startswith("mutagen/") and not name.endswith("/"):
                    target = vendor / name
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_bytes(wheel.read(name))
                if name.endswith("/COPYING"):
                    (notices / "Mutagen.txt").write_bytes(wheel.read(name))
        shutil.copyfile(downloaded["mutagen"]["source"], sources / "mutagen.tar.gz")

        print("Building the MP3 analysis tools...", flush=True)
        ffmpeg_dir = work / "ffmpeg-source"
        ffmpeg_dir.mkdir()
        extract(downloaded["ffmpeg"]["source"], ffmpeg_dir)
        ffmpeg = ffmpeg_dir / f"ffmpeg-{lock['ffmpeg']['version']}"
        run(["./configure", *FFMPEG_FLAGS], cwd=ffmpeg, log=work / "configure.log")
        run(["make", f"-j{jobs}"], cwd=ffmpeg, log=work / "compile.log")
        tools = contents / "MacOS/tools"
        tools.mkdir()
        for name in ("ffmpeg", "ffprobe"):
            shutil.copy2(ffmpeg / name, tools / name)
        ffmpeg_licenses = notices / "FFmpeg"
        ffmpeg_licenses.mkdir()
        for path in [ffmpeg / "LICENSE.md", *ffmpeg.glob("COPYING.*")]:
            shutil.copy2(path, ffmpeg_licenses / path.name)
        # The enabled JPEG decoder contains IJG code with an attribution requirement.
        (ffmpeg_licenses / "JPEG.txt").write_text(
            "This software is based in part on the work of the Independent JPEG Group.\n"
        )
        shutil.copyfile(downloaded["ffmpeg"]["source"], sources / "ffmpeg.tar.xz")
        (sources / "ffmpeg-configure.json").write_text(json.dumps(FFMPEG_FLAGS, indent=2) + "\n")

        mp3_dir = work / "mp3rgain"
        mp3_dir.mkdir()
        extract(downloaded["mp3rgain"]["binary"], mp3_dir)
        binaries = [path for path in mp3_dir.rglob("mp3rgain") if path.is_file()]
        if len(binaries) != 1:
            raise RuntimeError("mp3rgain archive must contain exactly one executable")
        binary = binaries[0]
        run(["lipo", str(binary), "-thin", "arm64", "-output", str(tools / "mp3rgain")])
        mp3_source = work / "mp3rgain-source"
        mp3_source.mkdir()
        extract(downloaded["mp3rgain"]["source"], mp3_source)
        source = mp3_source / f"mp3rgain-{lock['mp3rgain']['version']}"
        shutil.copyfile(source / "LICENSE", notices / "mp3rgain.txt")
        shutil.copyfile(downloaded["mp3rgain"]["source"], sources / "mp3rgain.tar.gz")
        print("Collecting dependency licenses and corresponding source...", flush=True)
        rust_sources(source, python, cache, sources / "Rust-crates", notices / "Rust-crates")
        shutil.copyfile(snapshot / "LICENSE", notices / "LUFSpot-MIT.txt")
        shutil.copyfile(ffmpeg / "COPYING.GPLv3", notices / "GPL-3.0.txt")
        notice = (
            "LUFSpot's original source files retain their MIT license. The combined LUFSpot/Mutagen "
            "program is distributed under GPLv3. Mutagen is GPL-2.0-or-later; FFmpeg is LGPL-2.1-or-later "
            "in this build; Python and mp3rgain and their dependencies retain their own licenses.\n"
            "Full license texts and copyright notices are in this directory. Matching LUFSpot, "
            "Mutagen, FFmpeg, mp3rgain and Rust dependency source is in LUFSpot-sources.tar.gz. "
            "Make matching source available when sharing the app. This archive can be a separate "
            "download; recipients do not have to download it. It includes the build scripts "
            "and checksum-pinned dependency URLs. Python's distribution license inventory is in Python/.\n"
            "This is a local ad-hoc signed build. It is not Developer ID signed or notarized.\n"
        )
        (notices / "README.txt").write_text(notice)
        (contents / "Resources/release-dependencies.json").write_bytes(lock_file.read_bytes())
        (sources / "README.txt").write_text(
            notice + "\nTo rebuild on Apple Silicon, run make build-release in LUFSpot/.\n"
        )
        shutil.copytree(notices, sources / "Licenses")
        print("Ad-hoc signing and verifying the relocated app...", flush=True)
        sign(app)
        archive = work / "LUFSpot-sources.tar.gz"
        source_archive(sources, archive)
        run(
            [
                str(python),
                "-I",
                "-B",
                str(snapshot / "tools/verify_release.py"),
                str(app),
                "--sources",
                str(archive),
            ]
        )
        publish_local(app, archive, dist)
        print(f"Built {dist / 'LUFSpot.app'}\nSource companion: {dist / archive.name}")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--jobs",
        type=int,
        default=min(os.cpu_count() or 1, 4),
        help="Number of parallel build jobs (1 to 32; default: %(default)s)",
    )
    args = parser.parse_args()
    if not 1 <= args.jobs <= 32:
        parser.error("--jobs must be between 1 and 32")
    try:
        directory = ROOT / "build"
        if directory.is_symlink():
            raise RuntimeError("Build directory must not be a symlink")
        directory.mkdir(exist_ok=True)
        with (directory / "release.lock").open("w") as guard:
            try:
                fcntl.flock(guard, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as exc:
                raise RuntimeError(
                    "Another release build or packaging operation is running"
                ) from exc
            build(args.jobs)
    except (
        OSError,
        ValueError,
        RuntimeError,
        KeyError,
        TypeError,
        tarfile.TarError,
        zipfile.BadZipFile,
        subprocess.SubprocessError,
    ) as exc:
        parser.exit(1, f"Release build failed: {exc}\n")


if __name__ == "__main__":
    main()
