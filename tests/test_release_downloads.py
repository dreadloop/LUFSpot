"""Tool-free checks for download integrity, privacy and failed packaging."""

import io
import os
import pathlib
import plistlib
import shutil
import stat
import tarfile
import zipfile

import pytest

from app import package_release as P


@pytest.fixture
def app(tmp_path):
    app = tmp_path / "LUFSpot.app"
    binary = app / "Contents/MacOS/LUFSpot"
    binary.parent.mkdir(parents=True)
    binary.write_bytes(b"synthetic executable")
    binary.chmod(0o755)
    (binary.parent / "tool").symlink_to("LUFSpot")
    return app


def test_zip_preserves_executables_and_links_without_builder_metadata(app, tmp_path):
    first = tmp_path / "first.zip"
    P.write_zip(app, first, P.inventory(app))
    for path in [app, *app.rglob("*")]:
        os.utime(path, (1_600_000_000, 1_600_000_000), follow_symlinks=False)
    second = tmp_path / "second.zip"
    P.write_zip(app, second, P.inventory(app))
    assert second.read_bytes() == first.read_bytes()
    with zipfile.ZipFile(first) as archive:
        assert archive.testzip() is None
        assert not archive.comment
        for entry in archive.infolist():
            assert entry.date_time == P.ZIP_DATE
            assert not entry.extra and not entry.comment
            assert entry.create_system == 3
            assert entry.filename.startswith("LUFSpot.app/")
        executable = archive.getinfo("LUFSpot.app/Contents/MacOS/LUFSpot")
        assert executable.external_attr >> 16 == stat.S_IFREG | 0o755
        link = archive.getinfo("LUFSpot.app/Contents/MacOS/tool")
        assert stat.S_ISLNK(link.external_attr >> 16)
        assert archive.read(link) == b"LUFSpot"


@pytest.mark.parametrize("target", ["../../../../outside", "/absolute", "missing"])
def test_bundle_links_must_be_relative_internal_and_valid(app, target):
    link = app / "Contents/MacOS/tool"
    link.unlink()
    link.symlink_to(target)
    with pytest.raises(RuntimeError, match="Unsafe or broken bundle link"):
        P.inventory(app)


@pytest.mark.parametrize("name", [".DS_Store", "._private", "local.pyc", "bad\\name"])
def test_bundle_unwanted_files_are_rejected(app, name):
    (app / name).touch()
    with pytest.raises(RuntimeError, match="bundle"):
        P.inventory(app)


def test_bundle_special_files_are_rejected(app):
    os.mkfifo(app / "pipe")
    with pytest.raises(RuntimeError, match="Nonregular bundle entry"):
        P.inventory(app)


@pytest.mark.parametrize("damage", [None, "stale", "missing", "extra"])
def test_source_companion_must_match_entire_project_snapshot(tmp_path, damage):
    snapshot = {"backend/core.py": b"current code", "README.md": b"current docs"}
    files = dict(snapshot)
    if damage == "stale":
        files["README.md"] = b"old docs"
    elif damage == "missing":
        del files["README.md"]
    elif damage == "extra":
        files["private.py"] = b"should not be included"
    source = tmp_path / "source.tar.gz"
    with tarfile.open(source, "w:gz") as tar:
        for name, payload in files.items():
            member = tarfile.TarInfo("LUFSpot/" + name)
            member.size = len(payload)
            tar.addfile(member, io.BytesIO(payload))
    if damage:
        with pytest.raises(RuntimeError, match="make build-release"):
            P.check_project_sources(source, snapshot)
    else:
        P.check_project_sources(source, snapshot)


def test_failed_package_install_restores_previous_downloads(tmp_path, monkeypatch):
    target = tmp_path / "release-1.0.0"
    target.mkdir()
    (target / "old.zip").write_bytes(b"previous verified download")
    work = tmp_path / "staging"
    work.mkdir()
    staged = work / target.name
    staged.mkdir()
    (staged / "new.zip").write_bytes(b"new download")
    replace = pathlib.Path.replace

    def fail_install(path, destination):
        if path == staged:
            raise OSError("simulated disk error")
        return replace(path, destination)

    monkeypatch.setattr(pathlib.Path, "replace", fail_install)
    with pytest.raises(OSError, match="simulated disk error"):
        P.install_package(staged, target)
    assert (target / "old.zip").read_bytes() == b"previous verified download"
    assert not (target / "new.zip").exists()
    assert not (work / "previous").exists()


def test_package_cannot_replace_a_symlink_directory(tmp_path):
    target = tmp_path / "release-1.0.0"
    actual = tmp_path / "unrelated"
    actual.mkdir()
    target.symlink_to(actual, target_is_directory=True)
    staged = tmp_path / "staged"
    staged.mkdir()
    with pytest.raises(RuntimeError, match="symlink"):
        P.install_package(staged, target)
    assert target.is_symlink() and actual.is_dir() and staged.is_dir()


@pytest.mark.parametrize("failure", ["verification", "source_changed"])
def test_failed_packaging_preserves_previous_downloads_and_cleans_staging(
    tmp_path, app, monkeypatch, failure
):
    dist = tmp_path / "dist"
    dist.mkdir()
    app.rename(dist / app.name)
    app = dist / app.name
    info = {
        "CFBundleShortVersionString": "1.0.0",
        "CFBundleVersion": "1.0.0",
        "LUFSpotSelfContained": True,
    }
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
    sources = dist / "LUFSpot-sources.tar.gz"
    sources.write_bytes(b"synthetic source archive")
    previous = dist / "release-1.0.0"
    previous.mkdir()
    (previous / "old.zip").write_bytes(b"previous verified download")
    snapshot = {"pyproject.toml": b'version = "1.0.0"\n'}
    monkeypatch.setattr(P, "source_snapshot", lambda root: dict(snapshot))
    monkeypatch.setattr(P.verifier, "inspect_sources", lambda *args: None)
    monkeypatch.setattr(P, "check_project_sources", lambda *args: None)

    def extract_fixture(command, **kwargs):
        if command[0] == "/usr/bin/ditto":
            shutil.copytree(app, pathlib.Path(command[-1]) / app.name, symlinks=True)

    def verify_fixture(*args):
        if failure == "verification":
            raise RuntimeError("simulated verification failure")
        snapshot["pyproject.toml"] = b'version = "1.0.1"\n'

    monkeypatch.setattr(P.subprocess, "run", extract_fixture)
    monkeypatch.setattr(P.verifier, "verify", verify_fixture)
    with pytest.raises(RuntimeError, match="verification failure|source changed"):
        P.package(tmp_path)
    assert (previous / "old.zip").read_bytes() == b"previous verified download"
    assert sorted(p.name for p in dist.iterdir()) == [
        "LUFSpot-sources.tar.gz",
        "LUFSpot.app",
        "release-1.0.0",
    ]
