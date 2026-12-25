"""Packs the native material library into the distributions."""

from pathlib import Path
from typing import Final, override

from hatchling.builders.config import BuilderConfig
from hatchling.builders.hooks.plugin.interface import BuildHookInterface

# --- [VALUES] ---------------------------------------------------------------------------

_PACKED: Final = Path("materials/shaders/materials.metallib")

# --- [TYPES] ----------------------------------------------------------------------------


class MaterialLibraryHook(BuildHookInterface[BuilderConfig]):
    """Adds the native library, its shaders and their listing where this checkout or source distribution holds them."""

    @override
    def initialize(self, version: str, build_data: dict[str, dict[str, str]]) -> None:
        """Takes the shaders built last with the files beside them."""
        held = Path(self.root, _PACKED)
        projects: list[str] = self.config["projects"]
        built = (path for parent in held.parents for name in projects for path in parent.glob(f".artifacts/cmake/*/{name}/*.metallib"))
        shaders = held if held.exists() else max(built, key=lambda path: path.stat().st_mtime, default=None)
        target = Path("rasm/textures", _PACKED) if self.target_name == "wheel" else _PACKED
        if shaders is not None and version == "standard":
            build_data["force_include"].update({str(source): str(packed) for source, packed in zip(_files(shaders), _files(target), strict=True)})


# --- [OPERATIONS] -----------------------------------------------------------------------


def _files(shaders: Path, /) -> tuple[Path, ...]:
    """Names the shaders, their listing and the native library that opens them."""
    return shaders, shaders.with_suffix(".json"), shaders.with_name(f"lib{shaders.stem}.dylib")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MaterialLibraryHook"]
