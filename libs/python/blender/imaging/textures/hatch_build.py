"""Packs the listing of the native material library into the distributions, with the library and its shaders where this platform builds them."""

from pathlib import Path
import platform
import subprocess
import sys
from tempfile import TemporaryDirectory
from typing import override

from hatchling.builders.config import BuilderConfig
from hatchling.builders.hooks.plugin.interface import BuildHookInterface

# --- [TYPES] ----------------------------------------------------------------------------


class MaterialLibraryHook(BuildHookInterface[BuilderConfig]):
    """Adds the listing on every platform, and the library and shaders it belongs to where this checkout or source distribution holds them."""

    @override
    def initialize(self, version: str, build_data: dict[str, object]) -> None:
        """Packages one native build as a platform wheel, or the listing alone as a wheel for any platform."""
        if version != "standard":
            return
        native = self.config["platform"] == f"{sys.platform}-{platform.machine()}"
        if native and self.target_name == "wheel":
            build_data.update(infer_tag=True, pure_python=False)

        def files(shaders: Path, /) -> tuple[Path, ...]:
            return shaders.with_suffix(".json"), *((shaders, shaders.with_name(f"lib{shaders.stem}.dylib")) if native else ())

        target = Path("materials/shaders/materials.metallib")
        destinations = (*files(target), *((target.with_name("libmeshes.dylib"),) if native else ()))
        missing = tuple(str(file) for file in destinations if not Path(self.root, file).is_file())
        if not missing:
            build_data["artifacts"] = [str(file) for file in destinations]
            return

        root = next((root for root in Path(self.root).parents if (root / "CMakePresets.json").is_file()), None)
        if root is None:
            raise FileNotFoundError(f"This source distribution holds no {', '.join(missing)}. Build it on {self.config['platform']}, or build the wheel from a checkout")
        project, meshes = self.config["projects"]
        build = root / ".artifacts" / "cmake" / self.config["configuration"]
        sources = (*files(build / project / f"{project}.metallib"), build / meshes / f"lib{meshes}.dylib") if native else (self._listed(root / "libs/cpp"),)
        self.build_config.build_force_include.update(zip(map(str, sources), map(str, destinations), strict=True))

    def _listed(self, include: Path, /) -> Path:
        """Lists the stages from their declarations, compiling no shader, into a folder that lasts until the build ends."""
        self._scratch = TemporaryDirectory()
        listing, materials = Path(self._scratch.name, "materials.json"), include / "graphics/materials"
        declarations = (materials / "materials.h", materials / "preview.h", materials / "composition.metal", *sorted(materials.glob("*/*.metal")))
        subprocess.run((materials / "listing.sh", listing, include, *declarations), check=True)
        return listing


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MaterialLibraryHook"]
