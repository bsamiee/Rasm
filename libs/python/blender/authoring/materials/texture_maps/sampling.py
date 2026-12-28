"""Read image data and multilayer channels into shader inputs."""

from collections.abc import Mapping
from itertools import batched, chain
from pathlib import Path
from types import MappingProxyType
from typing import Final

import bpy
from expression import Ok, option, Some
import msgspec
import numpy
import PyOpenColorIO

from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.values import Value
from rasm.image_data.settings import ImageSettings
from rasm.nodes.controls.images import Generated, Loaded
from rasm.nodes.expressions.terms import Expr, Scalar, Term
from rasm.nodes.graphs.content import NodeSettings
from rasm.rasters.files.multilayer import Layer, Multilayer
from rasm.records.faults import Outcome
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


type ImageSource = Path | bpy.types.Image | NodeSettings | ImagePlane

# --- [OPERATIONS] -----------------------------------------------------------------------


def image_texture(source: ImageSource, coordinates: Term | None = None, /, *, settings: ImageSettings | None = None, members: Mapping[str, Value] = MappingProxyType({})) -> Expr:
    """Samples an Image ID as authored, or a file or named top-first float plane read under the settings."""
    content: NodeSettings | None
    match source:
        case bpy.types.Image():
            members = {**members, "image": IdName.of(source)}
            content = None
        case Path():
            content = Loaded(path=source, settings=settings or ImageSettings())
        case ImagePlane(name, planes) as held:
            content = Generated(ownership=FIELDS, content=content_hash(Generated, arrays=planes), name=name, pixels=lambda: Ok(Some(held.pixels())), settings=settings or DATA_SETTINGS)
        case Loaded() | Generated() if settings is not None:
            content = msgspec.structs.replace(source, settings=settings)
        case NodeSettings():
            content = source
    return Expr(
        kind=bpy.types.ShaderNodeTexImage,
        inputs=(("Vector", coordinates),) if coordinates is not None else (),
        members=members,
        content=option.of_optional(content),
        socket="Color",
        socket_type=bpy.types.NodeSocketColor,
    )


def image_fields(
    source: ImageSource, /, *, coordinates: Term | None = None, settings: ImageSettings = DATA_SETTINGS, members: Mapping[str, Value] = MappingProxyType({})
) -> tuple[Expr, Expr | float, Expr | float, Expr | float, Expr | float]:
    """Samples a color and its independent RGBA components, raw by default, each uniform channel of a named plane as its literal value."""
    image = image_texture(source, coordinates, settings=settings, members=members)
    planes = source.planes if isinstance(source, ImagePlane) and members.get("extension") != "CLIP" else ()
    limits = chain.from_iterable(zip(plane.min(axis=(0, 1)).tolist(), plane.max(axis=(0, 1)).tolist(), strict=True) for plane in planes)
    literal = {index: least for index, (least, most) in enumerate(limits) if least == most}
    return image, literal.get(0, image["Red"]), literal.get(1, image["Green"]), literal.get(2, image["Blue"]), literal.get(3, image["Alpha"])


def exr_fields(file: Multilayer, bindings: Mapping[str, tuple[Layer, str]], /, *, coordinates: Term | None = None) -> Outcome[dict[str, Scalar]]:
    """Samples independent named float channels in one EXR display window, uniform channels as literals."""
    keys = {key: (layer.part, layer.qualified(channel)) for key, (layer, channel) in bindings.items()}
    packs = tuple(batched(dict.fromkeys(keys.values()), 4))

    def sampled(planes: tuple[Plane, ...], /) -> dict[str, Scalar]:
        fields = {
            channel: term
            for pack, plane in zip(packs, planes, strict=True)
            for channel, term in zip(pack, image_fields(ImagePlane(f"{file.path.stem} {', '.join(name for _, name in pack)}", (plane,)), coordinates=coordinates)[1:])
        }
        return {key: fields[channel] for key, channel in keys.items()}

    return file.display_planes(packs).map(sampled)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ADDRESS_MODES", "ImagePlane", "ImageSource", "exr_fields", "image_fields", "image_texture"]
