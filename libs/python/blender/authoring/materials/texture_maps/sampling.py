"""Read image data into shader inputs."""

from collections.abc import Mapping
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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ImagePlane", "image_texture"]
