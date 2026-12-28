"""Read image data into shader inputs."""

from collections.abc import Mapping
from itertools import chain
from pathlib import Path
from types import MappingProxyType
from typing import Final

import bpy
from expression import Ok, Some
import msgspec
import numpy
import PyOpenColorIO

from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.rna.values import Value
from rasm.image_data.generated import GeneratedImage
from rasm.image_data.settings import ImageSettings
from rasm.nodes.expressions.values import Expr, Input
from rasm.nodes.settings import images
from rasm.nodes.settings.images import FileImage
from rasm.records.hashes import content_hash
from rasm.textures.materials.listing import Plane

# --- [VALUES] ---------------------------------------------------------------------------

FIELDS: Final = Ownership(kind=bpy.types.Image, key="material_fields", persistence=Persistence.USED)
DATA_SETTINGS: Final = ImageSettings(colorspace=PyOpenColorIO.ROLE_DATA, alpha_mode="CHANNEL_PACKED", use_view_as_render=False)
ADDRESS_MODES: Final[Mapping[str, tuple[str, str]]] = MappingProxyType({"periodic": ("REPEAT", "repeat"), "clamp": ("EXTEND", "clamp"), "constant": ("CLIP", "black"), "mirror": ("MIRROR", "mirror")})
MATERIALX_ADDRESS: Final[Mapping[str, str]] = MappingProxyType({blender: mode for mode, (blender, _) in ADDRESS_MODES.items()})
IMAGE_INTERPOLATION: Final[Mapping[str, str]] = MappingProxyType({mode.lower(): mode for mode in ("Closest", "Linear", "Cubic")})

# --- [TYPES] ----------------------------------------------------------------------------


class ImagePlane(msgspec.Struct, frozen=True, eq=False):
    """A named image of linear samples, whose planes are laid lane beside lane when a node takes the image."""

    name: str
    planes: tuple[Plane, ...]

    def pixels(self) -> Plane:
        """Lays the lanes of every plane side by side."""
        return numpy.concatenate(self.planes, axis=-1, dtype=numpy.float32)


type ImageSource = Path | bpy.types.Image | FileImage | GeneratedImage | ImagePlane

# --- [OPERATIONS] -----------------------------------------------------------------------


def image_texture(source: ImageSource, coordinates: Input = None, /, *, settings: ImageSettings | None = None, members: Mapping[str, Value] = MappingProxyType({})) -> Expr:
    """Samples an Image ID as authored, or a file, computed image or named top-first float plane read under the settings."""
    if not isinstance(source, ImagePlane):
        return images.image_texture(source, coordinates, settings=settings, members=members)
    plane = GeneratedImage(ownership=FIELDS, content=content_hash(GeneratedImage, arrays=source.planes), name=source.name, pixels=lambda: Ok(Some(source.pixels())), settings=settings or DATA_SETTINGS)
    return images.image_texture(plane, coordinates, members=members)


def image_fields(
    source: ImageSource, /, *, coordinates: Input | None = None, settings: ImageSettings = DATA_SETTINGS, members: Mapping[str, Value] = MappingProxyType({})
) -> tuple[Expr, Expr | float, Expr | float, Expr | float, Expr | float]:
    """Samples a color and its independent RGBA components, raw by default, each uniform channel of a named plane as its literal value."""
    image = image_texture(source, coordinates, settings=settings, members=members)
    planes = source.planes if isinstance(source, ImagePlane) and members.get("extension") != "CLIP" else ()
    limits = chain.from_iterable(zip(plane.min(axis=(0, 1)).tolist(), plane.max(axis=(0, 1)).tolist(), strict=True) for plane in planes)
    literal = {index: least for index, (least, most) in enumerate(limits) if least == most}
    return image, literal.get(0, image["Red"]), literal.get(1, image["Green"]), literal.get(2, image["Blue"]), literal.get(3, image["Alpha"])


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
