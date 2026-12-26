"""Packs the native material library into the distributions."""

from pathlib import Path
import platform
import sys
from typing import override

from hatchling.builders.config import BuilderConfig
from hatchling.builders.hooks.plugin.interface import BuildHookInterface

# --- [TYPES] ----------------------------------------------------------------------------


class MaterialLibraryHook(BuildHookInterface[BuilderConfig]):
    """Adds the native library, its shaders and their listing where this checkout or source distribution holds them."""

    @override
    def initialize(self, version: str, build_data: dict[str, object]) -> None:
        """Packages one native build's library, shaders, and listing as a platform wheel."""
        if version != "standard" or self.config["platform"] != f"{sys.platform}-{platform.machine()}":
            return

        def files(shaders: Path, /) -> tuple[str, str, str]:
            return str(shaders), str(shaders.with_suffix(".json")), str(shaders.with_name(f"lib{shaders.stem}.dylib"))

        target = Path("materials/shaders/materials.metallib")
        destinations = [*files(target), str(target.with_name("libmeshes.dylib"))]
        if self.target_name == "wheel":
            build_data.update(infer_tag=True, pure_python=False)
        if Path(self.root, target).is_file():
            build_data["artifacts"] = destinations
            return

        project, meshes = self.config["projects"]
        root = next(root for root in Path(self.root).parents if (root / "CMakePresets.json").is_file())
        build = root / ".artifacts" / "cmake" / self.config["configuration"]
        shaders = build / project / f"{project}.metallib"
        geometry = build / meshes / f"lib{meshes}.dylib"
        self.build_config.build_force_include.update(zip((*files(shaders), str(geometry)), destinations, strict=True))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MaterialLibraryHook"]
