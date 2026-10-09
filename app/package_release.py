"""Package and verify local release downloads without uploading anything.

Run with python3 -m app.package_release after make build-release, or use
make package-release to rebuild and package in one step.
"""

from __future__ import annotations

import argparse
import fcntl
import os
import pathlib
import plistlib
import re
import shutil
import stat
import subprocess
import tarfile
import tempfile
import zipfile

from tools import verify_release as verifier

from . import build_release as build

# Fixed metadata avoids recording the builder's identity, timezone or build time.
ZIP_DATE = (1980, 1, 1, 0, 0, 0)
Inventory = dict[str, tuple[str, int, str | None]]


def inventory(app: pathlib.Path) -> Inventory:
    result: Inventory = {}
    for path in [app, *sorted(app.rglob("*"))]:
        name = path.relative_to(app.parent).as_posix()
        mode = path.lstat().st_mode
        verifier.check("\\" not in name, f"Unsafe bundle name: {name}")
        verifier.check(
            path.name != ".DS_Store"
            and not path.name.startswith("._")
            and path.suffix != ".pyc"
            and "__pycache__" not in path.parts,
            f"Unwanted bundle entry: {name}",
        )
        if stat.S_ISLNK(mode):
            link = os.readlink(path)
            verifier.check(
                not pathlib.Path(link).is_absolute()
                and path.resolve().is_relative_to(app.resolve())
                and path.exists(),
                f"Unsafe or broken bundle link: {name}",
            )
            result[name] = ("link", stat.S_IMODE(mode), link)
        elif stat.S_ISDIR(mode):
            result[name] = ("directory", stat.S_IMODE(mode), None)
        else:
            verifier.check(stat.S_ISREG(mode), f"Nonregular bundle entry: {name}")
            verifier.check(not mode & 0o7000, f"Special permission bits on bundle file: {name}")
            result[name] = ("file", stat.S_IMODE(mode), build.digest(path))
    return result


def write_zip(app: pathlib.Path, output: pathlib.Path, entries: Inventory) -> None:
    """Preserve POSIX permissions and relative symlinks without copying xattrs."""
    kinds = {"directory": stat.S_IFDIR, "file": stat.S_IFREG, "link": stat.S_IFLNK}
    with zipfile.ZipFile(output, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as archive:
        for name, (kind, permissions, _) in sorted(entries.items()):
            path = app.parent / name
            entry = zipfile.ZipInfo(name + ("/" if kind == "directory" else ""), ZIP_DATE)
            entry.create_system = 3
            entry.compress_type = zipfile.ZIP_DEFLATED
            entry.external_attr = (kinds[kind] | permissions) << 16
            if kind == "directory":
                entry.external_attr |= 0x10
                archive.writestr(entry, b"")
            elif kind == "link":
                archive.writestr(entry, os.readlink(path).encode("utf-8"))
            else:
                entry.file_size = path.stat().st_size
                with path.open("rb") as source, archive.open(entry, "w") as destination:
                    shutil.copyfileobj(source, destination)
    with zipfile.ZipFile(output) as archive:
        verifier.check(archive.testzip() is None, "ZIP CRC check failed")
        verifier.check(not archive.comment, "Unexpected ZIP comment")
        names = [entry.filename.rstrip("/") for entry in archive.infolist()]
        verifier.check(
            len(names) == len(entries) and set(names) == set(entries),
            "ZIP contents differ from the app",
        )
        for entry in archive.infolist():
            verifier.check(
                not entry.extra and not entry.comment and entry.date_time == ZIP_DATE,
                "Unexpected ZIP metadata",
            )


def source_snapshot(root: pathlib.Path) -> dict[str, bytes]:
    return {p.relative_to(root).as_posix(): p.read_bytes() for p in build.source_files(root)}


def check_project_sources(archive: pathlib.Path, snapshot: dict[str, bytes]) -> None:
    """Refuse to label stale or incomplete source as the current release."""
    with tarfile.open(archive) as tar:
        own = {
            member.name.removeprefix("LUFSpot/"): member
            for member in tar.getmembers()
            if member.isfile() and member.name.startswith("LUFSpot/")
        }
        verifier.check(
            own.keys() == snapshot.keys(),
            "Source companion file list is stale; run make build-release",
        )
        for name, data in snapshot.items():
            stream = tar.extractfile(own[name])
            verifier.check(stream is not None, f"Cannot read source companion entry: {name}")
            assert stream is not None
            with stream:
                verifier.check(
                    stream.read() == data,
                    f"Source companion differs from current {name}; run make build-release",
                )


def install_package(staged: pathlib.Path, target: pathlib.Path) -> None:
    """Replace an existing local package only after verification, with rollback."""
    verifier.check(not target.is_symlink(), "Release package directory must not be a symlink")
    verifier.check(
        not target.exists() or target.is_dir(), "Release package path is not a directory"
    )
    previous = staged.parent / "previous"
    saved = False
    try:
        if target.exists():
            target.rename(previous)
            saved = True
        staged.replace(target)
    except BaseException:
        if saved:
            previous.replace(target)
        raise


def package(root: pathlib.Path) -> pathlib.Path:
    dist = root / "dist"
    app = dist / "LUFSpot.app"
    sources = dist / "LUFSpot-sources.tar.gz"
    verifier.check(
        not any(p.is_symlink() for p in (dist, app, sources)),
        "Release inputs must not be symlinks",
    )
    with (app / "Contents/Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    version = info["CFBundleShortVersionString"]
    verifier.check(
        isinstance(version, str) and re.fullmatch(r"\d+\.\d+\.\d+", version) is not None,
        "App version must be a major.minor.patch string",
    )
    verifier.check(info["CFBundleVersion"] == version, "App version fields differ")
    verifier.check(info.get("LUFSpotSelfContained") is True, "Expected a self-contained app")
    snapshot = source_snapshot(root)
    verifier.check(
        re.search(
            rb'^version = "' + re.escape(version.encode()) + rb'"$',
            snapshot["pyproject.toml"],
            re.M,
        )
        is not None,
        "App version differs from pyproject.toml; run make build-release",
    )
    verifier.inspect_sources(app, sources)
    check_project_sources(sources, snapshot)
    entries = inventory(app)
    source_hash = build.digest(sources)
    target = dist / f"release-{version}"
    verifier.check(not target.is_symlink(), "Release package directory must not be a symlink")
    with tempfile.TemporaryDirectory(prefix=".release-package-", dir=dist) as temporary:
        work = pathlib.Path(temporary)
        staged = work / target.name
        staged.mkdir()
        app_zip = staged / f"LUFSpot-{version}-macos-arm64.zip"
        print("Creating versioned downloads with anonymous archive metadata...", flush=True)
        write_zip(app, app_zip, entries)
        source_copy = staged / f"LUFSpot-{version}-sources.tar.gz"
        shutil.copyfile(sources, source_copy)
        verifier.check(build.digest(source_copy) == source_hash, "Source companion copy changed")
        with tempfile.TemporaryDirectory(
            prefix="lufspot-zip-check-", dir="/private/tmp"
        ) as extracted:
            destination = pathlib.Path(extracted) / "Extracted download with spaces"
            destination.mkdir()
            subprocess.run(
                ["/usr/bin/ditto", "-x", "-k", str(app_zip), str(destination)],
                check=True,
                timeout=60,
            )
            unpacked = destination / app.name
            verifier.check(inventory(unpacked) == entries, "ZIP extraction changed the app")
            print("Checking the extracted download and matching source...", flush=True)
            verifier.verify(unpacked, source_copy)
            verifier.check(inventory(unpacked) == entries, "Verification changed the extracted app")
        sums = staged / "SHA256SUMS"
        sums.write_text(
            "".join(build.digest(p) + "  " + p.name + "\n" for p in (app_zip, source_copy)),
            encoding="ascii",
        )
        subprocess.run(
            ["/usr/bin/shasum", "-a", "256", "-c", "SHA256SUMS"], cwd=staged, check=True, timeout=60
        )
        verifier.check(
            inventory(app) == entries and build.digest(sources) == source_hash,
            "Release inputs changed during packaging; rerun make package-release",
        )
        verifier.check(
            source_snapshot(root) == snapshot,
            "Project source changed during packaging; rerun make package-release",
        )
        install_package(staged, target)
    print("Verified local release files:", flush=True)
    for path in sorted(target.iterdir()):
        print(f"{path.relative_to(root)} ({path.stat().st_size} bytes)")
    return target


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.parse_args()
    try:
        directory = build.ROOT / "build"
        verifier.check(not directory.is_symlink(), "Build directory must not be a symlink")
        directory.mkdir(exist_ok=True)
        with (directory / "release.lock").open("w") as guard:
            try:
                fcntl.flock(guard, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as exc:
                raise RuntimeError("Another release build or package operation is running") from exc
            package(build.ROOT)
    except (
        OSError,
        RuntimeError,
        ValueError,
        KeyError,
        TypeError,
        tarfile.TarError,
        zipfile.BadZipFile,
        plistlib.InvalidFileException,
        subprocess.SubprocessError,
    ) as exc:
        parser.exit(1, f"Release packaging failed: {exc}\n")


if __name__ == "__main__":
    main()
