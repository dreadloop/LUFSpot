"""Tool-free regressions for release isolation and dependency integrity."""

import importlib.util
import io
import pathlib
import tarfile
from types import SimpleNamespace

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
    with pytest.raises(
        C.ToolError,
        match=rf"^A required component is missing or cannot run: {name}\. Reinstall LUFSpot\.$",
    ):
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
        "app/AppIcon.icon/Assets/Artwork.png",
        "app/AppIcon.icon/icon.json",
        "app/private-preview.png",
    ):
        path = tmp_path / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.touch()
    files = {p.relative_to(tmp_path).as_posix() for p in B.source_files(tmp_path)}
    assert "app/main.m" in files
    assert "app/AppIcon.icon/Assets/Artwork.png" in files
    assert "app/AppIcon.icon/icon.json" in files
    assert not files.intersection(
        {
            "docs/PRIVATE_AUDIT.md",
            "app/LUFSpot",
            "tests/__pycache__/local.py",
            "app/private-preview.png",
        }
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


@pytest.mark.parametrize("minor", ["3.13", "3.14"])
def test_runtime_pruning_preserves_versioned_interpreter_and_stable_link(tmp_path, minor):
    interpreter = tmp_path / f"bin/python{minor}"
    interpreter.parent.mkdir()
    interpreter.write_text("interpreter")
    (interpreter.parent / "python3").symlink_to(interpreter.name)
    library = tmp_path / f"lib/python{minor}"
    (library / "test").mkdir(parents=True)
    (library / "test/local.py").touch()
    (library / "json").mkdir()
    (library / "json/__init__.py").touch()
    B.prune_runtime(tmp_path, minor)
    assert interpreter.is_file()
    assert (interpreter.parent / "python3").resolve() == interpreter
    assert (library / "json/__init__.py").is_file()
    assert not (library / "test").exists()
    assert B.python_minor({"python": {"version": minor + ".1"}}) == minor


@pytest.mark.parametrize("version", ["../3.13", "3.13", None, 3.13])
def test_python_runtime_version_rejects_unsafe_or_incomplete_values(version):
    with pytest.raises(ValueError, match=r"3\.minor\.patch"):
        B.python_minor({"python": {"version": version}})


@pytest.mark.parametrize("fallback", [False, True])
def test_dependency_extraction_strips_special_and_writable_mode_bits(
    tmp_path, monkeypatch, fallback
):
    if fallback:
        monkeypatch.setattr(B, "tarfile", SimpleNamespace(open=tarfile.open))
    archive = tmp_path / "dependency.tar"
    with tarfile.open(archive, "w") as tar:
        member = tarfile.TarInfo("tool")
        member.mode = 0o6777
        member.size = 7
        tar.addfile(member, io.BytesIO(b"content"))
    destination = tmp_path / "unpacked"
    destination.mkdir()
    B.extract(archive, destination)
    assert (destination / "tool").read_bytes() == b"content"
    assert (destination / "tool").stat().st_mode & 0o6022 == 0


def test_release_verifier_requires_complete_license_inventory(tmp_path):
    spec = importlib.util.spec_from_file_location(
        "lufspot_verify_release",
        pathlib.Path(__file__).resolve().parents[1] / "tools/verify_release.py",
    )
    verifier = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(verifier)
    names = [
        "Mutagen.txt",
        "mp3rgain.txt",
        "GPL-3.0.txt",
        "LUFSpot-MIT.txt",
        "README.txt",
        "FFmpeg/LICENSE.md",
        "FFmpeg/COPYING.LGPLv2.1",
        "FFmpeg/JPEG.txt",
        "Python/LICENSE.txt",
        "Python/PYTHON.json",
        "Rust-crates/example/LICENSE-MIT",
    ]
    for name in names:
        path = tmp_path / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("license fixture")
    verifier.inspect_licenses(tmp_path)
    for name in names:
        path = tmp_path / name
        path.unlink()
        with pytest.raises(RuntimeError, match="license"):
            verifier.inspect_licenses(tmp_path)
        path.write_text("license fixture")


@pytest.mark.parametrize("damage", [None, "backend", "dependency", "missing_rust", "identity"])
def test_source_companion_verification_requires_matching_anonymous_sources(tmp_path, damage):
    import hashlib
    import json

    spec = importlib.util.spec_from_file_location(
        "lufspot_verify_release",
        pathlib.Path(__file__).resolve().parents[1] / "tools/verify_release.py",
    )
    verifier = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(verifier)
    app = tmp_path / "LUFSpot.app"
    resources = app / "Contents/Resources"
    (resources / "lufspot").mkdir(parents=True)
    sources = tmp_path / "sources"
    sources.mkdir()
    payload = b"synthetic dependency archive"
    lock = {
        name: {"source": {"sha256": hashlib.sha256(payload).hexdigest()}}
        for name in ("mutagen", "ffmpeg", "mp3rgain")
    }
    lock_bytes = json.dumps(lock).encode()
    (resources / "release-dependencies.json").write_bytes(lock_bytes)
    files = {
        "LUFSpot/app/release-dependencies.json": lock_bytes,
        "mutagen.tar.gz": payload,
        "ffmpeg.tar.xz": payload,
        "mp3rgain.tar.gz": payload,
    }
    for name in ("lufspot_core.py", "lufspot_worker.py"):
        (resources / "lufspot" / name).write_bytes(b"bundled source")
        files[f"LUFSpot/backend/{name}"] = b"bundled source"
    for name in (
        "LUFSpot/app/build_release.py",
        "LUFSpot/app/build_app.sh",
        "LUFSpot/app/main.m",
        "LUFSpot/tools/verify_release.py",
        "LUFSpot/Makefile",
        "README.txt",
        "Licenses/README.txt",
        "ffmpeg-configure.json",
        "Rust-crates/example.crate",
    ):
        files[name] = b"fixture"
    if damage == "backend":
        files["LUFSpot/backend/lufspot_core.py"] = b"different code"
    elif damage == "dependency":
        files["ffmpeg.tar.xz"] = b"incorrect source"
    elif damage == "missing_rust":
        files.pop("Rust-crates/example.crate")
    for name, value in files.items():
        path = sources / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(value)
    archive = tmp_path / "sources.tar.gz"
    B.source_archive(sources, archive)
    if damage == "identity":
        with tarfile.open(archive) as tar:
            entries = [
                (member, tar.extractfile(member).read() if member.isfile() else None)
                for member in tar
            ]
        with tarfile.open(archive, "w:gz") as tar:
            for member, value in entries:
                member.uname = "unexpected-builder"
                tar.addfile(member, io.BytesIO(value) if value is not None else None)
    if damage:
        with pytest.raises(RuntimeError):
            verifier.inspect_sources(app, archive)
    else:
        verifier.inspect_sources(app, archive)
