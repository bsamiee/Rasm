"""Texture maps, and the file names that tell them."""

from collections.abc import Iterable, Mapping
from enum import IntEnum
from functools import cache
from pathlib import Path
import re
from types import MappingProxyType
from typing import Literal, Self

from rasm.records.names import words

# --- [TYPES] ----------------------------------------------------------------------------


class MapKind(IntEnum):
    """A texture's filename conventions, OpenPBR input, normal orientation and packed channels."""

    BASE_COLOR = 1, ("base_color", "base_map", "albedo", "diffuse", "diff", "colour", "color", "col"), "base_color"
    METALLIC = 2, ("metallic", "metalness", "metal"), "base_metalness"
    SPECULAR = 3, ("specular", "spec"), "specular_weight"
    GLOSS = 4, ("glossiness", "gloss", "smoothness")
    ROUGHNESS = 5, ("roughness", "rough"), "specular_roughness"
    NORMAL_DX = 6, ("normal_dx", "nor_dx", "nrm_dx"), "", "DIRECTX"
    NORMAL = 7, ("normal_gl", "normal", "nor", "nrm", "norm"), "", "OPENGL"
    BUMP = 8, ("bump",)
    DISPLACEMENT = 9, ("displacement", "disp", "height", "height_map")
    TRANSMISSION = 10, ("transmission", "transmissive"), "transmission_weight"
    EMISSION = 11, ("emission", "emissive", "emit"), "emission_color"
    ALPHA = 12, ("alpha", "opacity"), "geometry_opacity"
    OCCLUSION_ROUGHNESS_METALLIC = 13, ("occlusion_roughness_metallic", "orm", "arm")
    ROUGHNESS_METALLIC_OCCLUSION = 14, ("roughness_metallic_occlusion", "rma")
    METALLIC_ROUGHNESS_OCCLUSION = 15, ("metallic_roughness_occlusion", "mra")
    MASK = 16, ("mask_map",)
    OCCLUSION = 17, ("ambient_occlusion", "occlusion", "ao")

    aliases: tuple[str, ...]
    input: str
    convention: Literal["OPENGL", "DIRECTX"] | None

    def __new__(cls, value: int, aliases: tuple[str, ...], term: str = "", convention: Literal["OPENGL", "DIRECTX"] | None = None) -> Self:
        """Associates a persistent map role with file and shading conventions."""
        member = int.__new__(cls, value)
        member._value_, member.aliases, member.input, member.convention = value, aliases, term, convention
        return member

    @classmethod
    def of(cls, path: Path, /, *, names: Mapping["MapKind", tuple[str, ...]] = MappingProxyType({})) -> "MapKind | None":
        """Finds the map a file name tells, `names` adding words to it. A single letter counts as the last word alone, before the number of a tile.

        Returns:
            The map whose name stands nearest the end, the longest one there, or `None` for a tie or no name.
        """
        stem = "_".join(words(path.stem))
        places = {kind: max(((found.end(), len(found.group())) for word in (*kind.aliases, *names.get(kind, ())) for found in _map_pattern(word).finditer(stem)), default=(0, 0)) for kind in cls}
        nearest = max(places.values())
        match tuple(kind for kind, place in places.items() if place == nearest and any(place)):
            case (kind,):
                return kind
            case _:
                return None

    @classmethod
    def of_files(cls, paths: Iterable[Path], /, *, names: Mapping["MapKind", tuple[str, ...]] = MappingProxyType({})) -> "dict[Path, MapKind | None]":
        """Finds the map each file of one surface holds.

        A single file whose name tells none is the color where no other file is and every other name goes on
        from its own, as `bricks` beside `bricks_normal`. So is a file that stands alone.

        Returns:
            Map of each file, `None` where nothing tells it.
        """
        kinds = {path: cls.of(path, names=names) for path in paths}
        spelled = {path: tuple(map(str.casefold, words(path.stem))) for path in kinds}
        match tuple(path for path, kind in kinds.items() if kind is None):
            case (lone,) if cls.BASE_COLOR not in kinds.values() and all(name[: len(spelled[lone])] == spelled[lone] for name in spelled.values()):
                return kinds | {lone: cls.BASE_COLOR}
            case _:
                return kinds

    @property
    def lanes(self) -> Mapping[int, "MapKind"]:
        """Surface properties by zero-based channel index in a packed map."""
        match self:
            case MapKind.OCCLUSION_ROUGHNESS_METALLIC:
                return {0: MapKind.OCCLUSION, 1: MapKind.ROUGHNESS, 2: MapKind.METALLIC}
            case MapKind.ROUGHNESS_METALLIC_OCCLUSION:
                return {0: MapKind.ROUGHNESS, 1: MapKind.METALLIC, 2: MapKind.OCCLUSION}
            case MapKind.METALLIC_ROUGHNESS_OCCLUSION:
                return {0: MapKind.METALLIC, 1: MapKind.ROUGHNESS, 2: MapKind.OCCLUSION}
            case MapKind.MASK:
                return {0: MapKind.METALLIC, 1: MapKind.OCCLUSION, 3: MapKind.GLOSS}
            case _:
                return {}


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def _map_pattern(alias: str, /) -> re.Pattern[str]:
    return re.compile(rf"(?<![a-z]){'_?'.join(words(alias))}{'(?=(?:_[0-9]{4})?$)' if len(alias) == 1 else '(?![a-z])'}", re.IGNORECASE)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MapKind"]
