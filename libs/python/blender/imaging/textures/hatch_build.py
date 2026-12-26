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
        if version != "standard" or sys.platform != "darwin" or platform.machine() != "arm64":
            return

        def files(shaders: Path, /) -> tuple[str, str, str]:
            return str(shaders), str(shaders.with_suffix(".json")), str(shaders.with_name(f"lib{shaders.stem}.dylib"))

        target = Path("materials/shaders/materials.metallib")
        held = Path(self.root, target)
        project, meshes = self.config["projects"]
        roots = (root for root in Path(self.root).parents if (root / "CMakePresets.json").is_file())
        build = next((root / ".artifacts" / "cmake" / "xcode" for root in roots), None)
        native = target.with_name("libmeshes.dylib")
        shaders, geometry = (
            (held, Path(self.root, native))
            if held.is_file() or build is None
            else (build / project / f"{project}.metallib", build / meshes / f"lib{meshes}.dylib")
        )
        self.build_config.build_force_include.update(zip((*files(shaders), str(geometry)), (*files(target), str(native)), strict=True))
        if self.target_name == "wheel":
            build_data.update(infer_tag=True, pure_python=False)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MaterialLibraryHook"]
