"""Packs the native libraries of this package into its distributions, each with what its build wrote beside it, or the listing of materials alone."""

import os
from pathlib import Path
import platform
import subprocess
import sys
from tempfile import TemporaryDirectory
from typing import Final, override

from hatchling.builders.config import BuilderConfig
from hatchling.builders.hooks.plugin.interface import BuildHookInterface
from packaging.tags import mac_platforms

# --- [VALUES] ---------------------------------------------------------------------------

_FOLDER: Final = Path("materials/shaders")
_LOOKS: Final = {"{}-looks.json": "looks.json", "{}-looks": "looks"}

# --- [TYPES] ----------------------------------------------------------------------------


class NativeLibraryHook(BuildHookInterface[BuilderConfig]):
    """Adds the libraries `projects` names, each under the last part of its name, where this checkout or source distribution holds them."""

    @override
    def initialize(self, version: str, build_data: dict[str, object]) -> None:
        """Packages one native build as a platform wheel, or the listing alone as a wheel for any platform, which `WHEEL_PLATFORM=any` asks for where both build.

        Either holds the measured looks of the materials with their pictures where the native build has formed them.
        An editable install gets the listing in its environment, at the place a wheel holds it, and a warning where the declarations cannot be listed.

        Raises:
            FileNotFoundError: A source distribution made on another platform lacks the libraries of this one.
        """
        names = {project: project.partition("-")[2] for project in self.config["projects"]}
        listing = f"{next(iter(names.values()))}.json"
        root = next((root for root in Path(self.root).parents if (root / "CMakePresets.json").is_file()), None)
        if version != "standard":
            if root is not None:
                try:
                    build_data["force_include_editable"] = {str(self._listed(root / "libs/cpp", listing)): self._placed(listing)}
                except (OSError, subprocess.CalledProcessError) as error:
                    self.app.display_warning(f"This install holds no material listing, so designs and texture sets are refused. {error}")
            return
        native = self.config["platform"] == os.environ.get("WHEEL_PLATFORM", f"{sys.platform}-{platform.machine()}")
        if native and self.target_name == "wheel":
            build_data.update(pure_python=False, tag=f"py3-none-{next(mac_platforms(self._oldest_system()))}")
        if root is None:
            needed = [f"lib{name}.dylib" for name in names.values()] if native else []
            missing = [file for file in (listing, *needed) if not Path(self.root, _FOLDER, file).is_file()]
            if missing:
                raise FileNotFoundError(f"This source distribution holds no {', '.join(missing)}. Build it on {self.config['platform']}, or build the wheel from a checkout")
            build_data["artifacts"] = [f"{_FOLDER.as_posix()}/**"]
            return
        build = root / ".artifacts" / "cmake" / self.config["configuration"]
        needed, beside = (("lib{}.dylib", "{}.json"), ("{}.metallib", "{}.mtl4archive")) if native else ((), ())
        packed = {
            str(source): self._placed(place.format(name))
            for project, name in names.items()
            for form, place in {**{form: form for form in (*needed, *beside)}, **_LOOKS}.items()
            if (source := build / project / form.format(project)).exists() or form in needed
        }
        listed = {} if native else {str(self._listed(root / "libs/cpp", listing)): self._placed(listing)}
        self.build_config.build_force_include.update(listed | packed)

    def _placed(self, name: str, /) -> str:
        """Finds where the distribution being built holds a file, a wheel under the import path of the package."""
        return Path(self.build_config.get_distribution_path(f"./{(_FOLDER / name).as_posix()}")).as_posix()

    @staticmethod
    def _oldest_system() -> tuple[int, int] | None:
        """Oldest macOS the libraries load on, the deployment target their build read, or this machine's version without one."""
        match os.environ.get("MACOSX_DEPLOYMENT_TARGET", "").split("."):
            case [str(major), *rest] if major:
                return int(major), int(rest[0]) if rest else 0
            case _:
                return None

    def _listed(self, include: Path, name: str, /) -> Path:
        """Lists the stages from their declarations, compiling no shader."""
        self._scratch = TemporaryDirectory()
        listing = Path(self._scratch.name, name)
        subprocess.run((include / "graphics/shading/listing/listing.sh", listing, include, "graphics/materials", "graphics/shading"), check=True)
        return listing


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
