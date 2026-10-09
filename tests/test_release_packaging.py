"""Tool-free regressions for release isolation and dependency integrity."""

import importlib.util
import io
import pathlib
import tarfile

import lufspot_core as C
import pytest

SPEC = importlib.util.spec_from_file_location(
    "lufspot_build_release", pathlib.Path(__file__).resolve().parents[1] / "app/build_release.py"
)
B = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(B)


@pytest.fixture
def bundled_tools(tmp_path, monkeypatch):
    resources = tmp_path / "LUFSpot.app/Contents/Resources/lufspot"
    resources.mkdir(parents=True)
    tools = tmp_path / "LUFSpot.app/Contents/MacOS/tools"
    tools.mkdir(parents=True)
    for name in ("ffmpeg", "ffprobe", "mp3rgain"):
        binary = tools / name
        binary.write_text("fixture")
        binary.chmod(0o755)
    monkeypatch.setattr(C, "_MODULE_DIR", str(resources))
    monkeypatch.setattr(C, "MUTAGEN_AVAILABLE", True)
    monkeypatch.setenv("LUFSPOT_BUNDLED_RUNTIME", "1")
    monkeypatch.setenv("PATH", "/untrusted-tools")

    def unexpected_discovery(*args, **kwargs):
        raise AssertionError("A release must not search for host audio tools")

    monkeypatch.setattr(C.shutil, "which", unexpected_discovery)
    return tools


def test_release_ignores_host_tools_and_uses_bundle_paths(bundled_tools):
    tools = C.find_tools()
    for name in ("ffmpeg", "ffprobe", "mp3rgain"):
        assert tools[name] == str(bundled_tools / name)
    assert tools["env"]["PATH"] == f"{bundled_tools}:/usr/bin:/bin"


@pytest.mark.parametrize("name", ["ffmpeg", "ffprobe", "mp3rgain"])
@pytest.mark.parametrize("damage", ["missing", "not_executable"])
def test_broken_release_never_falls_back_to_installed_tools(bundled_tools, name, damage):
    path = bundled_tools / name
    if damage == "missing":
        path.unlink()
    else:
        path.chmod(0o644)
    with pytest.raises(C.ToolError, match=f"Bundled component is missing or damaged: {name}"):
        C.find_tools()


def test_corrupt_cached_dependency_is_rejected_without_unpacking(tmp_path, monkeypatch):
    expected = "0" * 64
    (tmp_path / expected).write_bytes(b"corrupt archive")

    def unexpected_download(*args, **kwargs):
        raise AssertionError("A corrupt cache must fail before any download or extraction")

    monkeypatch.setattr(B.urllib.request, "urlopen", unexpected_download)
    with pytest.raises(RuntimeError, match="Invalid cached dependency"):
        B.fetch({"sha256": expected, "url": "https://example.invalid/archive"}, tmp_path)


@pytest.mark.parametrize("name", ["../outside", "/absolute", "a/../../outside", "a\\outside"])
def test_unsafe_dependency_archive_paths_are_rejected(tmp_path, name):
    archive = tmp_path / "dependency.tar"
    with tarfile.open(archive, "w") as tar:
        member = tarfile.TarInfo(name)
        member.size = 7
        tar.addfile(member, io.BytesIO(b"content"))
    with pytest.raises(ValueError, match="Unsafe archive path"):
        B.extract(archive, tmp_path / "unpacked")
    assert not (tmp_path / "outside").exists()


def test_dependency_archive_cannot_create_external_symlink(tmp_path):
    archive = tmp_path / "dependency.tar"
    with tarfile.open(archive, "w") as tar:
        member = tarfile.TarInfo("link")
        member.type = tarfile.SYMTYPE
        member.linkname = "../../outside"
        tar.addfile(member)
    with pytest.raises(ValueError, match="escapes extraction"):
        B.extract(archive, tmp_path / "unpacked")


def test_source_archive_has_no_builder_identity_or_timestamps(tmp_path):
    sources = tmp_path / "source"
    sources.mkdir()
    (sources / "module.py").write_text("print('source')\n")
    archive = tmp_path / "sources.tar.gz"
    B.source_archive(sources, archive)
    with tarfile.open(archive) as tar:
        member = tar.getmember("module.py")
        assert (member.uid, member.gid, member.uname, member.gname, member.mtime) == (
            0,
            0,
            "",
            "",
            0,
        )
        assert tar.extractfile(member).read() == b"print('source')\n"


def test_source_allowlist_excludes_local_audits_and_build_products(tmp_path):
    for name in (
        "docs/PRIVATE_AUDIT.md",
        "app/LUFSpot",
        "tests/__pycache__/local.py",
        "app/main.m",
    ):
        path = tmp_path / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.touch()
    files = {p.relative_to(tmp_path).as_posix() for p in B.source_files(tmp_path)}
    assert "app/main.m" in files
    assert not files.intersection(
        {"docs/PRIVATE_AUDIT.md", "app/LUFSpot", "tests/__pycache__/local.py"}
    )


def test_failed_source_companion_install_restores_previous_app_and_source(tmp_path, monkeypatch):
    dist = tmp_path / "dist"
    dist.mkdir()
    old_app = dist / "LUFSpot.app"
    old_app.mkdir()
    (old_app / "version").write_text("previous")
    old_source = dist / "LUFSpot-sources.tar.gz"
    old_source.write_bytes(b"previous source")
    new_app = tmp_path / "new.app"
    new_app.mkdir()
    (new_app / "version").write_text("new")
    source = tmp_path / "new-source.tar.gz"
    source.write_bytes(b"new source")
    replace = pathlib.Path.replace

    def fail_companion(path, target):
        if path.name == "LUFSpot-sources.tar.gz":
            raise OSError("simulated disk error")
        return replace(path, target)

    monkeypatch.setattr(pathlib.Path, "replace", fail_companion)
    with pytest.raises(OSError, match="simulated disk error"):
        B.publish_local(new_app, source, dist)
    assert (old_app / "version").read_text() == "previous"
    assert old_source.read_bytes() == b"previous source"
    assert sorted(p.name for p in dist.iterdir()) == ["LUFSpot-sources.tar.gz", "LUFSpot.app"]


def test_runtime_pruning_removes_development_and_tk_files_but_keeps_runtime(tmp_path):
    names = [
        "include/Python.h",
        "share/man/python.1",
        "lib/libpython3.13.dylib",
        "lib/libtcl9tk9.0.dylib",
        "lib/thread3.0/library.dylib",
        "lib/python3.13/site-packages/pip/__init__.py",
        "lib/python3.13/json/__init__.py",
        "lib/python3.13/lib-dynload/_tkinter.so",
        "bin/python3.13",
        "bin/pip",
    ]
    for name in names:
        path = tmp_path / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("fixture")
    B.prune_runtime(tmp_path)
    remaining = {p.relative_to(tmp_path).as_posix() for p in tmp_path.rglob("*") if p.is_file()}
    assert remaining == {
        "lib/libpython3.13.dylib",
        "lib/python3.13/json/__init__.py",
        "bin/python3.13",
    }
