"""Extension roots, member integrity and installed module origins."""

from collections.abc import Callable
import hashlib
from pathlib import Path
import sys
import tomllib
from types import ModuleType
from zipfile import BadZipFile, ZipFile

from expression.collections import seq
import pytest

from rasm.blender_host.archive import InstalledOrigins, read_manifest, verify_archive_members, verify_installed_archive
from rasm.records.faults import Outcome, Reason
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_read_manifest_decodes_valid_archive_and_refuses_corrupt_inputs(tmp_path: Path, probe_archive: Callable[[str], Path], probe_source: Path) -> None:
    """`read_manifest` decodes valid extension manifests and returns `Reason.UNREADABLE` on bad archives."""
    valid = probe_archive("")
    manifest = settled(read_manifest(valid))
    properties = tomllib.loads((probe_source / "blender_manifest.toml").read_text(encoding="utf-8"))
    assert (manifest.id, manifest.version, manifest.name) == (properties["id"], properties["version"], properties["name"])

    missing_manifest = tmp_path / "no-manifest.zip"
    with ZipFile(missing_manifest, "w") as packed:
        packed.writestr("__init__.py", "")
    refused(read_manifest(missing_manifest), Reason.UNREADABLE, subject=str(missing_manifest))
    refused(verify_archive_members(missing_manifest, tmp_path / "without-manifest"), Reason.UNREADABLE, subject=str(missing_manifest))

    corrupt = tmp_path / "corrupt.zip"
    corrupt.write_bytes(b"not a zip")
    refused(read_manifest(corrupt), Reason.UNREADABLE)

    bad_toml = tmp_path / "bad-toml.zip"
    with ZipFile(bad_toml, "w") as packed:
        packed.writestr("blender_manifest.toml", 'id = "broken\n')
    faults = refused(read_manifest(bad_toml), Reason.UNREADABLE)
    assert "blender_manifest.toml" in faults[0].message

    invalid_id = tmp_path / "invalid-id.zip"
    with ZipFile(invalid_id, "w") as packed:
        packed.writestr("blender_manifest.toml", 'id = "invalid-id"\nversion = "0.1.0"\n')
    assert "invalid-id" in refused(read_manifest(invalid_id), Reason.INVALID)[0].message


def test_archive_selects_one_extension_root(tmp_path: Path, probe_archive: Callable[[str], Path], probe_source: Path) -> None:
    """Verify Blender selects a single wrapped extension, with precedence for a root manifest."""
    prefix = "release/extension"
    archive = probe_archive(prefix)
    installed = tmp_path / "installed"
    with ZipFile(archive) as packed:
        packed.extractall(tmp_path)
    (tmp_path / prefix).rename(installed)
    asset = "assets/text/readme.txt"
    payload = b"An asset owned by the extension.\n"
    (installed / asset).parent.mkdir(parents=True)
    (installed / asset).write_bytes(payload)
    with ZipFile(archive, "a") as packed:
        packed.mkdir(prefix)
        packed.writestr(f"{prefix}/{asset}", payload)
        packed.writestr("release/README.md", "Release notes")
        packed.writestr(".metadata/blender_manifest.toml", "unrelated")

    assert settled(read_manifest(archive)).id == tomllib.loads((probe_source / "blender_manifest.toml").read_text(encoding="utf-8"))["id"]
    expected = frozenset(file.relative_to(installed).as_posix() for file in installed.rglob("*") if file.is_file())
    assert settled(verify_archive_members(archive, installed)) == (len(expected), expected)

    drive_qualified = tmp_path / "drive-qualified.zip"
    member = f"{prefix}/C:/asset.txt"
    with ZipFile(drive_qualified, "w") as packed:
        packed.write(probe_source / "blender_manifest.toml", f"{prefix}/blender_manifest.toml")
        packed.writestr(member, payload)
    fault = refused(read_manifest(drive_qualified), Reason.OUTSIDE, subject=str(drive_qualified))[0]
    assert member in fault.message

    with ZipFile(archive, "a") as packed:
        packed.writestr("release/another/blender_manifest.toml", "unrelated")
    faults = refused(read_manifest(archive), Reason.INVALID)
    assert all(prefix in faults[0].message for prefix in ("release/extension", "release/another"))

    with ZipFile(archive, "a") as packed:
        packed.writestr("blender_manifest.toml", 'id = "root_extension"\nversion = "0.2.0"\n')
    assert settled(read_manifest(archive)).id == "root_extension"


def test_verify_archive_members_detects_match_corruption_absence_and_zip_slip(tmp_path: Path, probe_archive: Callable[[str], Path], probe_source: Path) -> None:
    """`verify_archive_members` verifies exact SHA-256 digests and catches tampering, missing files, and path escape."""
    archive = probe_archive("")
    members = {"vendor/one/__init__.py": b"one\n", "vendor/two/__init__.py": b'PAYLOAD = "two"\n'}
    with ZipFile(archive, "a") as packed:
        seq.iter(lambda member: packed.writestr(member, members[member]))(members)
        packed.mkdir("empty")
    installed = tmp_path / "installed"
    with ZipFile(archive) as packed:
        packed.extractall(installed)

    count, names = settled(verify_archive_members(archive, installed))
    assert names == frozenset({*(file.name for file in probe_source.iterdir() if file.suffix in {".py", ".toml"}), *members})
    assert count == len(names)

    member = "vendor/two/__init__.py"
    entry = installed / member
    tampered = b'PAYLOAD = "TWO"\n'
    corrupt = tmp_path / "corrupt-payload.zip"
    corrupt.write_bytes(archive.read_bytes().replace(members[member], tampered, 1))
    fault = refused(verify_archive_members(corrupt, installed), Reason.UNREADABLE, cause=BadZipFile)[0]
    assert str(corrupt) in fault.subject
    assert member in fault.subject

    entry.write_bytes(tampered)
    mismatch = refused(verify_archive_members(archive, installed), Reason.INVALID, subject=str(entry.resolve()))[0]
    assert hashlib.sha256(tampered).hexdigest() in mismatch.message
    assert hashlib.sha256(members[member]).hexdigest() in mismatch.message

    entry.unlink()
    assert refused(verify_archive_members(archive, installed), Reason.ABSENT)[0].member == member

    escaping = tmp_path / "escape.zip"
    with ZipFile(escaping, "w") as packed:
        packed.writestr("../outside.py", "escape")
    refused(verify_archive_members(escaping, installed), Reason.OUTSIDE)

    entry.write_bytes(members[member])
    with ZipFile(archive, "a") as packed, pytest.warns(UserWarning, match="Duplicate name"):
        packed.writestr(member, members[member])
    duplicate = refused(verify_archive_members(archive, installed), Reason.INVALID)[0]
    assert member in duplicate.message


def test_verify_installed_archive_attests_loaded_identity_and_origins(tmp_path: Path, monkeypatch: pytest.MonkeyPatch, probe_archive: Callable[[str], Path]) -> None:
    """Tie an enabled extension and its vendored origins to installed archive members."""
    archive = probe_archive("")
    installed = tmp_path / settled(read_manifest(archive)).id
    relative_library = "vendored/helpers/__init__.py"
    with ZipFile(archive, "a") as packed:
        packed.writestr(relative_library, "VALUE = 42\n")
    with ZipFile(archive) as packed:
        packed.extractall(installed)
    package = f"bl_ext.test_repository.{installed.name}"
    module = ModuleType(package)
    monkeypatch.setitem(sys.modules, package, module)

    def verify(name: str, /, **libraries: Path) -> Outcome[InstalledOrigins]:
        return verify_installed_archive(archive, installed, name, library_origins=libraries, blender_version="5.4", blender_build_hash="test", blender_binary="blender")

    refused(verify(package), Reason.UNMET, subject=package)
    vars(module)["__addon_enabled__"] = True
    refused(verify(package), Reason.ABSENT, subject=package)

    entry = installed / "__init__.py"
    library = installed / relative_library
    module.__file__ = str(library)
    refused(verify(package), Reason.OUTSIDE, subject=package)

    module.__file__ = str(entry)
    origins = settled(verify(package, helpers=library))
    assert origins.extension_origin == str(entry.resolve())
    assert origins.library_origins == {"helpers": str(library.resolve())}
    assert origins.archive_sha256 == hashlib.sha256(archive.read_bytes()).hexdigest()
    assert origins.verified_members == sum(file.is_file() for file in installed.rglob("*"))

    extra = installed / "extra.py"
    extra.write_bytes(library.read_bytes())
    assert refused(verify(package, helpers=extra), Reason.ABSENT)[0].member == extra.name

    outside = tmp_path / "helpers.py"
    outside.write_bytes(library.read_bytes())
    refused(verify(package, helpers=outside), Reason.OUTSIDE, subject=package)

    another = "bl_ext.test_repository.another_extension"
    monkeypatch.setitem(sys.modules, another, module)
    refused(verify(another), Reason.OUTSIDE, subject=another)
