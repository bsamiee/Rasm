"""Packs the listing of the native material library into the distributions, with the library, its shaders and the looks of its materials where this platform builds them."""

import os
from pathlib import Path
import platform
import subprocess
import sys
from tempfile import TemporaryDirectory
from typing import override

from hatchling.builders.config import BuilderConfig
from hatchling.builders.hooks.plugin.interface import BuildHookInterface
from packaging.tags import mac_platforms

# --- [TYPES] ----------------------------------------------------------------------------


class MaterialLibraryHook(BuildHookInterface[BuilderConfig]):
    """Adds the listing on every platform, and the library and shaders it belongs to where this checkout or source distribution holds them."""

    @override
    def initialize(self, version: str, build_data: dict[str, object]) -> None:
        """Packages one native build as a platform wheel, or the listing alone as a wheel for any platform, which `WHEEL_PLATFORM=any` asks for where both build.

        Either holds the measured looks of the materials with their pictures where the native build has formed them.

        An editable install gets the listing in its environment, at the place a wheel holds it, and a warning where the declarations cannot be listed.

        Raises:
            FileNotFoundError: A source distribution made on another platform lacks the library of this one.
        """
        target = Path("materials/shaders/materials.metallib")
        root = next((root for root in Path(self.root).parents if (root / "CMakePresets.json").is_file()), None)
        self._scratch = TemporaryDirectory()
        listing = Path(self._scratch.name, "materials.json")
        if version != "standard":
            if root is not None:
                self._listed_for_editing(root / "libs/cpp", listing, build_data, f"rasm/textures/{target.with_suffix('.json').as_posix()}")
            return
        native = self.config["platform"] == os.environ.get("WHEEL_PLATFORM", f"{sys.platform}-{platform.machine()}")
        if native and self.target_name == "wheel":
            build_data.update(pure_python=False, tag=f"py3-none-{next(mac_platforms(self._oldest_system()))}")

        def files(shaders: Path, /) -> tuple[Path, ...]:
            return shaders.with_suffix(".json"), *((shaders, shaders.with_name(f"lib{shaders.stem}.dylib")) if native else ())

        destinations = (*files(target), *((target.with_name("libmeshes.dylib"),) if native else ()))
        looks = target.with_name("looks.json"), target.with_name("looks")
        if root is None:
            missing = tuple(str(file) for file in destinations if not Path(self.root, file).is_file())
            if missing:
                raise FileNotFoundError(f"This source distribution holds no {', '.join(missing)}. Build it on {self.config['platform']}, or build the wheel from a checkout")
            build_data["artifacts"] = [str(file) for file in (*destinations, *looks)]
            return
        project, meshes = self.config["projects"]
        build = root / ".artifacts" / "cmake" / self.config["configuration"]
        sources = (*files(build / project / f"{project}.metallib"), build / meshes / f"lib{meshes}.dylib") if native else (self._listed(root / "libs/cpp", listing),)
        measured = build / project / f"{project}-looks.json"
        formed = zip((measured, measured.with_suffix("")), looks, strict=True) if measured.is_file() else ()
        self.build_config.build_force_include.update({str(source): str(place) for source, place in (*zip(sources, destinations, strict=True), *formed)})

    @staticmethod
    def _oldest_system() -> tuple[int, int] | None:
        """Oldest macOS the library loads on, the deployment target its build read, or this machine's version without one."""
        match os.environ.get("MACOSX_DEPLOYMENT_TARGET", "").split("."):
            case [str(major), *rest] if major:
                return int(major), int(rest[0]) if rest else 0
            case _:
                return None

    def _listed_for_editing(self, include: Path, listing: Path, build_data: dict[str, object], place: str, /) -> None:
        try:
            build_data["force_include_editable"] = {str(self._listed(include, listing)): place}
        except (OSError, subprocess.CalledProcessError) as error:
            self.app.display_warning(f"This install holds no material listing, so designs and texture sets are refused. {error}")

    @staticmethod
    def _listed(include: Path, listing: Path, /) -> Path:
        """Lists the stages from their declarations, compiling no shader."""
        subprocess.run((include / "graphics/shading/listing/listing.sh", listing, include, "graphics/materials", "graphics/shading"), check=True)
        return listing


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
