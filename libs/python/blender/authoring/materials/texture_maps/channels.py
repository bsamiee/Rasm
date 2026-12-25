"""Recognize texture maps and normal conventions from filenames."""

from collections.abc import Mapping
from enum import IntEnum
from functools import cache
from pathlib import Path
import re
from types import MappingProxyType
from typing import Final, Literal, Self

from expression import NOTHING, Option, Some
import PyOpenColorIO

from rasm.image_data.sources.tags import Tag
from rasm.nodes.expressions.terms import Component
from rasm.records.fields import words

# --- [VALUES] ---------------------------------------------------------------------------

DATA_TAG: Final = Tag(space=Some(PyOpenColorIO.ROLE_DATA), alpha=Some("CHANNEL_PACKED"), view_as_render=Some(False))

# --- [TYPES] ----------------------------------------------------------------------------


class MapKind(IntEnum):
    """A texture map with filename aliases and its direct shader input, or the roles its channels pack."""

    BASE_COLOR = 1, ("basecolor", "base_color", "albedo", "diffuse", "diff", "colour", "color", "col"), "Base Color"
    METALLIC = 2, ("metallic", "metalness", "metal"), "Base Metalness"
    SPECULAR = 3, ("specular", "spec"), "Specular Weight"
    GLOSS = 4, ("glossiness", "gloss", "smoothness")
    ROUGHNESS = 5, ("roughness", "rough"), "Specular Roughness"
    NORMAL_DX = 6, ("normal_dx", "normaldx", "nor_dx", "nrm_dx"), None, "DIRECTX"
    NORMAL = 7, ("normal_gl", "normal", "nor", "nrm", "norm"), None, "OPENGL"
    BUMP = 8, ("bump",)
    DISPLACEMENT = 9, ("displacement", "disp", "height")
    TRANSMISSION = 10, ("transmission", "transmissive"), "Transmission Weight"
    EMISSION = 11, ("emission", "emissive", "emit"), "Emission Color"
    ALPHA = 12, ("alpha", "opacity"), "Geometry Opacity"
    OCCLUSION_ROUGHNESS_METALLIC = 13, ("occlusion_roughness_metallic", "orm", "arm"), None, None, (("Green", "ROUGHNESS"), ("Blue", "METALLIC"))
    ROUGHNESS_METALLIC_OCCLUSION = 14, ("roughness_metallic_occlusion", "rma"), None, None, (("Red", "ROUGHNESS"), ("Green", "METALLIC"))
    METALLIC_ROUGHNESS_OCCLUSION = 15, ("metallic_roughness_occlusion", "mra"), None, None, (("Red", "METALLIC"), ("Green", "ROUGHNESS"))
    MASK = 16, ("mask_map",), None, None, (("Red", "METALLIC"), ("Alpha", "GLOSS"))

    aliases: tuple[str, ...]
    socket: str | None
    convention: Literal["OPENGL", "DIRECTX"] | None
    packed: tuple[tuple[Component, str], ...]

    def __new__(
        cls,
        value: int,
        aliases: tuple[str, ...],
        socket: str | None = None,
        convention: Literal["OPENGL", "DIRECTX"] | None = None,
        packed: tuple[tuple[Component, str], ...] = (),
    ) -> Self:
        """Associates a persistent map role with its aliases, shader input, axis convention and the roles its channels hold."""
        member = int.__new__(cls, value)
        member._value_, member.aliases, member.socket, member.convention, member.packed = value, aliases, socket, convention, packed
        return member

    @property
    def lanes(self) -> Mapping[Component, "MapKind"]:
        """Roles of the channels of a packed map. Occlusion is left out, as renders find their own."""
        return {channel: MapKind[name] for channel, name in self.packed}

    @property
    def tag(self) -> Tag:
        """Uses the loaded image's color space for color maps and the OCIO data role otherwise."""
        return Tag() if self in {MapKind.BASE_COLOR, MapKind.EMISSION} else DATA_TAG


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
    return re.compile(rf"(?<![a-z]){'_'.join(words(alias))}(?![a-z])", re.IGNORECASE)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MapKind", "map_kind"]
