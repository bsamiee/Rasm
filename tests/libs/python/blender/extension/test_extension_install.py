"""Extension archive SHA-256 integrity, offline host isolation, and clean enable/disable lifecycle."""

from pathlib import Path
import subprocess
import sys

import bpy
import pytest

from rasm.blender_host.archive import read_manifest, verify_archive_members, verify_installed_archive
from rasm.blender_host.runner import BlenderProfile
from rasm.testing import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _installed_directory(manifest_id: str, /) -> Path:
    preferences = bpy.context.preferences
    assert preferences is not None
    (repository,) = (repo for repo in preferences.extensions.repos if repo.module == "user_default")
    return Path(repository.directory).resolve() / manifest_id


def _install_archive(archive: Path, profile: BlenderProfile) -> Path:
    manifest = settled(read_manifest(archive))
    completed = subprocess.run(
        (bpy.app.binary_path, "--offline-mode", "--factory-startup", "-noaudio", "--command", "extension", "install-file", "--repo", "user_default", str(archive)),
        cwd=profile.root,
        env=profile.environment,
        capture_output=True,
        text=True,
        check=False,
    )
    assert completed.returncode == 0, completed.stderr or completed.stdout
    return profile.resources / "extensions" / "user_default" / manifest.id


def test_installed_archive_matches_sha256_and_runs_offline_as_sole_extension(blender_archive: Path) -> None:
    """Installed extension matches the packed zip SHA-256 member-by-member, runs offline, and is the sole enabled extension."""
    manifest = settled(read_manifest(blender_archive))
    package = f"bl_ext.user_default.{manifest.id}"
    installed = _installed_directory(manifest.id)

    assert bpy.app.online_access is False
    preferences = bpy.context.preferences
    assert preferences is not None
    enabled = tuple(entry.module for entry in preferences.addons if entry.module.startswith("bl_ext."))
    assert enabled == (package,)

    origins = settled(
        verify_installed_archive(blender_archive, installed, package, blender_version=bpy.app.version_string, blender_build_hash=bpy.app.build_hash.decode("ascii"), blender_binary=bpy.app.binary_path)
    )
    assert origins.verified_members > 0
    assert Path(origins.extension_origin) == installed / "__init__.py"


@pytest.mark.timeout(120)
@pytest.mark.blender_subprocess
def test_extension_disables_and_reenables_cleanly(blender_archive: Path, tmp_path: Path) -> None:
    """Disabling and re-enabling the installed extension in an isolated profile succeeds cleanly without errors."""
    profile = BlenderProfile.create(tmp_path / "toggle")
    manifest = settled(read_manifest(blender_archive))
    installed = _install_archive(blender_archive, profile)
    count, names = settled(verify_archive_members(blender_archive, installed))
    assert count >= 3
    assert {"blender_manifest.toml", "__init__.py"} <= names

    package = f"bl_ext.user_default.{manifest.id}"
    script = (
        f"import bpy, site, sys\n"
        f"for entry in {tuple(sys.path)!r}:\n"
        f"    if entry not in sys.path:\n"
        f"        site.addsitedir(entry)\n"
        f"pkg = {package!r}\n"
        f"assert bpy.ops.preferences.addon_enable(module=pkg) == {{'FINISHED'}}\n"
        f"assert vars(sys.modules[pkg]).get('__addon_enabled__') is True\n"
        f"assert bpy.ops.preferences.addon_disable(module=pkg) == {{'FINISHED'}}\n"
        f"assert not any(a.module == pkg for a in bpy.context.preferences.addons)\n"
        f"assert bpy.ops.preferences.addon_enable(module=pkg) == {{'FINISHED'}}\n"
        f"assert any(a.module == pkg for a in bpy.context.preferences.addons)\n"
        f"assert vars(sys.modules[pkg]).get('__addon_enabled__') is True\n"
    )
    completed = subprocess.run(
        (bpy.app.binary_path, "--offline-mode", "--background", "--factory-startup", "-noaudio", "--python-exit-code", "1", "--python-expr", script),
        cwd=profile.root,
        env=profile.environment,
        capture_output=True,
        text=True,
        check=False,
    )
    assert completed.returncode == 0, completed.stderr or completed.stdout
