"""Offline host isolation and the extension lifecycle in a fresh Blender profile."""

from pathlib import Path
import subprocess
import sys
from types import ModuleType

import bpy
import pytest

from rasm.blender_host.archive import read_manifest, verify_archive_members
from rasm.blender_host.runner import BlenderProfile
from rasm.testing import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def test_installed_extension_runs_alone_offline(addon: ModuleType) -> None:
    """The host keeps only the verified extension enabled throughout the offline session."""
    preferences = bpy.context.preferences
    assert preferences is not None
    assert not bpy.app.online_access
    assert tuple(entry.module for entry in preferences.addons if entry.module.startswith("bl_ext.")) == (addon.__name__,)


@pytest.mark.timeout(120)
@pytest.mark.blender_subprocess
def test_extension_disables_and_reenables_cleanly(blender_archive: Path, tmp_path: Path) -> None:
    """Disabling and re-enabling the installed extension in an isolated profile succeeds cleanly without errors."""
    profile = BlenderProfile.create(tmp_path / "toggle")
    manifest = settled(read_manifest(blender_archive))
    install = subprocess.run(
        (bpy.app.binary_path, "--offline-mode", "--factory-startup", "-noaudio", "--command", "extension", "install-file", "--repo", "user_default", str(blender_archive)),
        cwd=profile.root,
        env=profile.environment,
        capture_output=True,
        text=True,
        check=False,
    )
    assert install.returncode == 0, install.stderr or install.stdout
    installed = profile.resources / "extensions" / "user_default" / manifest.id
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
