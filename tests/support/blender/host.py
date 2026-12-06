"""Verifies the loaded add-on and runs a case inside Blender's Python."""

from collections.abc import Generator
import hashlib
from importlib import import_module
import os
from pathlib import Path
import runpy
import sys
import tomllib
import traceback
from types import ModuleType
from typing import TypedDict
from zipfile import ZipExtFile, ZipFile

import bpy

# --- [MODELS] ---------------------------------------------------------------------------


class Origins(TypedDict):
    """Loaded files and the verified package that supplied them."""

    blender_version: str
    blender_build_hash: str
    blender_binary: str
    archive: str
    archive_sha256: str
    extension_origin: str
    library_origin: str
    verified_members: int


# --- [OPERATIONS] -----------------------------------------------------------------------


def _origin(module: ModuleType) -> Path:
    assert module.__file__ is not None, f"Module has no origin: {module.__name__}"
    return Path(module.__file__).resolve()


def _digest(path: Path) -> str:
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


# --- [COMPOSITION] ----------------------------------------------------------------------


def main() -> None:
    """Runs a case to completion and records its verdict before Blender quits."""
    expected_build, *arguments = sys.argv[sys.argv.index("--") + 1 :]
    build = bpy.app.build_hash.decode("ascii")
    assert build == expected_build, f"Blender build {build}, expected {expected_build}"
    assert not bpy.app.online_access, "Blender is online"
    preferences = bpy.context.preferences
    assert preferences is not None
    resource = Path(os.environ["BLENDER_USER_RESOURCES"]).resolve()
    assert Path(bpy.utils.user_resource("CONFIG")).resolve() == resource / "config"
    (repository,) = (repo for repo in preferences.extensions.repos if repo.module == "user_default")
    directory = Path(repository.directory).resolve()
    assert directory == resource / "extensions" / "user_default"
    if not arguments:
        assert not any(each.module.startswith("bl_ext.") for each in preferences.addons)
        return
    package_path, script, report = arguments
    archive, result = Path(package_path), Path(report)
    msgspec = import_module("msgspec")
    with ZipFile(archive) as packed:
        manifest = tomllib.loads(packed.read("blender_manifest.toml").decode("utf-8"))
        package = f"bl_ext.{directory.name}.{manifest['id']}"
        assert tuple(each.module for each in preferences.addons if each.module.startswith("bl_ext.")) == (package,), f"{package} is not the only enabled extension"
        addon = sys.modules[package]
        assert vars(addon).get("__addon_enabled__") is True, f"{package} did not finish registration"
        installed = (directory / manifest["id"]).resolve()
        assert installed.is_relative_to(directory)
        origin = _origin(addon)
        assert origin == installed / "__init__.py", f"Extension loaded from {origin}"
        library = _origin(import_module(f"{package}.rasm.extension"))
        assert library == installed / "rasm" / "extension" / "__init__.py", f"Library loaded from {library}"
        members = [member for member in packed.infolist() if not member.is_dir()]
        for member in members:
            target = (installed / member.filename).resolve()
            assert target.is_relative_to(installed)
            with packed.open(member) as stream:
                assert isinstance(stream, ZipExtFile)
                assert hashlib.file_digest(stream, "sha256").hexdigest() == _digest(target), f"Installed file differs from archive: {target}"
        assert {origin.relative_to(installed).as_posix(), library.relative_to(installed).as_posix()} <= {member.filename for member in members}

    origins: Origins = {
        "blender_version": bpy.app.version_string,
        "blender_build_hash": build,
        "blender_binary": bpy.app.binary_path,
        "archive": archive.name,
        "archive_sha256": _digest(archive),
        "extension_origin": str(origin),
        "library_origin": str(library),
        "verified_members": len(members),
    }

    def steps() -> Generator[float]:
        if Path(script).is_absolute():
            namespace = runpy.run_path(script)
        else:
            module = import_module(f".{script}", addon.__name__)
            assert _origin(module) == origin.with_name(f"{script}.py")
            namespace = vars(module)
        returned = namespace["run"](addon, result.parent)
        if returned is not None:
            assert isinstance(returned, Generator), f"{script} did not return a case generator"
            for delay in returned:
                assert isinstance(delay, float), f"Invalid UI timer interval: {delay!r}"
                assert delay >= 0, f"Invalid UI timer interval: {delay!r}"
                yield delay

    case = steps()

    def recorded(failure: str = "") -> None:
        status = "failed" if failure else "passed"
        result.write_bytes(msgspec.json.format(msgspec.json.encode({"status": status, **origins, "failure": failure}), indent=2) + b"\n")

    if bpy.app.background:
        complete = object()
        try:
            assert next(case, complete) is complete, "Background case requested a UI timer"
        except BaseException:
            recorded(traceback.format_exc())
            raise
        recorded()
        return

    preferences.view.show_splash = False

    def advance() -> float | None:
        try:
            assert bpy.context.window_manager is not None
            window = bpy.context.window_manager.windows[0]
            with bpy.context.temp_override(window=window):
                return next(case)
        except StopIteration:
            try:
                recorded()
            finally:
                bpy.ops.wm.quit_blender()
            return None
        except BaseException:
            try:
                recorded(traceback.format_exc())
            finally:
                bpy.ops.wm.quit_blender()
            raise

    bpy.app.timers.register(advance, persistent=True)


if __name__ == "__main__":
    main()
