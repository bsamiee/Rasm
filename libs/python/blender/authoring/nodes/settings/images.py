"""Images a node shows, from a file or computed, and the node that shows one."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import partial
from pathlib import Path
from types import MappingProxyType
from typing import override

import bpy
from expression import Ok, Option, Some
from expression.extra.result import catch
import msgspec.structs

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.ownership import OwnershipTag
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.structs import BpyStruct, find_struct, struct_at
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import differing, write
from rasm.image_data.generated import GeneratedImage
from rasm.image_data.images import load_image
from rasm.image_data.settings import ImageSettings
from rasm.nodes.expressions.values import Expr, Input
from rasm.nodes.settings.contents import NodeSettings, stamped_mark
from rasm.nodes.trees.links import socket_at
from rasm.records.faults import combined, Fault, Outcome
from rasm.records.hashes import ContentHash
from rasm.records.transactions import commit

# --- [TYPES] ----------------------------------------------------------------------------


class ImageFrames(msgspec.Struct, frozen=True, kw_only=True):
    """Image sequence start, duration, and offset in frames."""

    frame_start: int
    frame_duration: int
    frame_offset: int


class FileImage(NodeSettings, frozen=True, kw_only=True):
    """File, movie, sequence, or tiled image a node shows, or one layer and pass of an OpenEXR file."""

    path: Path | str
    settings: ImageSettings = ImageSettings()
    frames: ImageFrames | None = None
    layer_name: str | None = None
    pass_name: str | None = None
    packed: bool = False

    @property
    def user(self) -> Mapping[str, Value]:
        """What the image user of the node is told, by member."""
        frames = {} if self.frames is None else msgspec.structs.asdict(self.frames)
        return {**frames, **{name: value for name, value in (("layer_name", self.layer_name), ("pass_name", self.pass_name)) if value is not None}}

    @override
    def holds(self, live: bpy.types.Node, namespace: str, /) -> Outcome[bool]:
        def shown(image: bpy.types.Image) -> Outcome[bool]:
            return self.settings.matches(image, str(self.path)).map(lambda same: same and (not self.packed or image.packed_file is not None))

        wanted = self.user
        told = framed_holder(live).map(lambda user: not differing(user, wanted)) if wanted else Ok(True)
        return combined(told, shown_image(live).map(shown).default_value(Ok(False))).map(lambda same, read: same and read)

    @override
    def apply(self, live: bpy.types.Node, namespace: str, scope: ExitStack | None, rollback: ExitStack, /) -> Outcome[None]:
        def shown(image: bpy.types.Image) -> Outcome[None]:
            placed, wanted = show_image(live, image, rollback).map(lambda _: None), self.user
            return placed.bind(lambda _: framed_holder(live)).bind(lambda user: write(user, wanted, scope=rollback)).map(lambda _: None) if wanted else placed

        def packed(image: bpy.types.Image) -> Outcome[None]:
            return catch(image.pack, exception=RuntimeError)().map_error(partial(Fault.of, BlenderReason.REFUSED, image)).bind(lambda _: shown(image))

        with ExitStack() as loading:
            loaded = load_image(self.path, self.settings, check_existing=not self.packed, scope=loading)
            return commit(loaded.bind(packed if self.packed else shown), loading, scope)


class GeneratedImageSettings(NodeSettings, frozen=True, kw_only=True):
    """Image a program computes, as a node shows it, none where it has no pixels."""

    image: GeneratedImage

    @property
    @override
    def digest_form(self) -> object:
        """The declaration of the image, which holds without its pixels."""
        return self.image.declaration

    @override
    def holds(self, live: bpy.types.Node, namespace: str, /) -> Outcome[bool]:
        def empty() -> Outcome[bool]:
            return self.image.identity.map(lambda identity: OwnershipTag.read(namespace, live).map(lambda mark: mark.content) == Some(identity))

        return shown_image(live).map(lambda image: self.image.matches(image, namespace)).default_with(empty)

    @override
    def apply(self, live: bpy.types.Node, namespace: str, scope: ExitStack | None, rollback: ExitStack, /) -> Outcome[None]:
        def shown(identity: ContentHash, image: Option[bpy.types.Image]) -> Outcome[None]:
            return show_image(live, image.to_optional(), rollback).bind(lambda _: stamped_mark(namespace, live, identity if image.is_none() else None))

        return combined(self.image.identity, self.image.acquire(namespace, scope=scope)).bind(shown)


# --- [OPERATIONS] -----------------------------------------------------------------------


def image_texture(
    image: bpy.types.Image | Path | FileImage | GeneratedImage, coordinates: Input = None, /, *, settings: ImageSettings | None = None, members: Mapping[str, Value] = MappingProxyType({})
) -> Expr:
    """Builds the image node of whichever tree is being built, read at coordinates where that node takes them.

    Args:
        image: Image of the file, shown as it is, or a file or computed image.
        coordinates: Place to read, the node's own default without one.
        settings: Color space, alpha and source to read a file or computed image under, in place of its own.
        members: Properties of the node.

    Returns:
        The color, with the alpha as its own output.
    """
    match image:
        case bpy.types.Image():
            members, content = {**members, "image": IdName.of(image)}, None
        case Path():
            content = FileImage(path=image, settings=ImageSettings() if settings is None else settings)
        case FileImage():
            content = image if settings is None else msgspec.structs.replace(image, settings=settings)
        case GeneratedImage():
            content = GeneratedImageSettings(image=image if settings is None else msgspec.structs.replace(image, settings=settings))
    inputs = () if coordinates is None else (("Vector", coordinates),)
    return Expr(kind=bpy.types.ShaderNodeTexImage, inputs=inputs, members=members, content=content, socket=0, socket_type=bpy.types.NodeSocketColor)


def image_holder(live: bpy.types.Node, /) -> Outcome[tuple[BpyStruct, str]]:
    """Finds what holds a node's image: a property of the node, or the `Image` input of a Geometry Nodes one."""
    return Ok((live, "image")) if "image" in live.bl_rna.properties else socket_at(live.inputs, "Image").map(lambda socket: (socket, "default_value"))


def shown_image(live: bpy.types.Node, /) -> Option[bpy.types.Image]:
    """Reads the image a node shows."""
    return image_holder(live).to_option().bind(lambda held: struct_at(*held, bpy.types.Image))


def show_image(live: bpy.types.Node, image: bpy.types.Image | None, rollback: ExitStack, /) -> Outcome[bool]:
    """Gives a node an image, which a rollback takes back together with the layer and pass that assigning one resets."""
    for user in find_struct(live, bpy.types.ImageUser).to_option().to_list():
        rollback.callback(write, user, {"layer_name": user.layer_name, "pass_name": user.pass_name})
    return image_holder(live).bind(lambda held: write(held[0], {held[1]: image}, scope=rollback)).map(bool)


def framed_holder(live: bpy.types.Node) -> Outcome[bpy.types.ImageUser | bpy.types.CompositorNodeImage | bpy.types.CompositorNodeCryptomatteV2]:
    """Finds the frame controls of an image node, which compositor nodes hold themselves."""
    return Ok(live) if isinstance(live, bpy.types.CompositorNodeImage | bpy.types.CompositorNodeCryptomatteV2) else find_struct(live, bpy.types.ImageUser)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FileImage", "GeneratedImageSettings", "ImageFrames", "image_texture"]
