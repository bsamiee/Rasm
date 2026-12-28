"""Recognize texture maps and normal conventions from filenames."""

from collections.abc import Mapping
from enum import IntEnum
from functools import cache
from pathlib import Path
import re
from types import MappingProxyType
from typing import Literal, Self

from expression import NOTHING, Option, Some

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


def map_kind(path: Path, /, *, aliases: Mapping[MapKind, tuple[str, ...]] = MappingProxyType({})) -> Option[MapKind]:
    """Returns the role with the longest matching filename alias, or Nothing for a tie."""
    stem = "_".join(words(path.stem))
    matches = {kind: max((len(match.group()) for word in (*kind.aliases, *aliases.get(kind, ())) if (match := _map_pattern(word).search(stem))), default=0) for kind in MapKind}
    longest = max(matches.values())
    match tuple(kind for kind, size in matches.items() if size == longest and size):
        case (kind,):
            return Some(kind)
        case _:
            return NOTHING


@cache
def _map_pattern(alias: str, /) -> re.Pattern[str]:
    return re.compile(rf"(?<![a-z]){'_?'.join(words(alias))}(?![a-z])", re.IGNORECASE)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MapKind", "map_kind"]
