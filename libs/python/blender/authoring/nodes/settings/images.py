"""Images a node shows, from a file or computed, and the node that shows one."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import partial
from itertools import chain
from pathlib import Path
from types import MappingProxyType
from typing import override

import bpy
from expression import NOTHING, Ok, Option, Some
from expression.extra.result import catch
import msgspec.structs
from rasm.nodes.expressions.values import Expr, Input
from rasm.nodes.settings.contents import NodeSettings, stamped_mark
from rasm.nodes.trees.sockets import socket_at

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.ownership import OwnershipTag
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.availability import find_struct
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.structs import BpyStruct, struct_at
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import differing
from rasm.image_data.generated import GeneratedImage
from rasm.image_data.images import load_image
from rasm.image_data.settings import ImageSettings
from rasm.nodes.trees.writes import applied_changes, written_member
from rasm.records.faults import combined, Fault, Outcome
from rasm.records.hashes import ContentHash

# --- [TYPES] ----------------------------------------------------------------------------


class ImageFrames(msgspec.Struct, frozen=True, kw_only=True):
    """Image sequence start, duration, and offset in frames."""

    frame_start: int
    frame_duration: int
    frame_offset: int

    @property
    def members(self) -> Mapping[RnaPath, Value]:
        """Frame settings by their native member path."""
        return {(name,): value for name, value in msgspec.structs.asdict(self).items()}


class FileImage(NodeSettings, frozen=True, kw_only=True):
    """File, movie, sequence, or tiled image a node shows."""

    path: Path | str
    settings: ImageSettings = ImageSettings()
    frames: ImageFrames | None = None
    packed: bool = False

    @override
    def holds(self, live: bpy.types.Node, namespace: str, /) -> Outcome[bool]:
        def shown(image: bpy.types.Image) -> Outcome[bool]:
            return self.settings.matches(image, str(self.path)).map(lambda same: same and (not self.packed or image.packed_file is not None))

        wanted = self.frames
        framed = Ok(True) if wanted is None else framed_holder(live).map(lambda user: not differing(user, wanted.members))
        return combined(framed, shown_image(live).map(shown).default_value(Ok(False))).map(lambda same, read: same and read)

    @override
    def apply(self, live: bpy.types.Node, namespace: str, scope: Option[ExitStack], rollback: ExitStack, /) -> Outcome[None]:
        def shown(image: bpy.types.Image) -> Outcome[None]:
            members = {} if self.frames is None else self.frames.members
            frames = (written_member(rollback, partial(framed_holder, live), path, value) for path, value in members.items())
            return applied_changes(chain((show_image(live, image, rollback),), frames)).map(lambda _: None)

        def packed(image: bpy.types.Image) -> Outcome[None]:
            return catch(image.pack, exception=RuntimeError)().map_error(partial(Fault.of, BlenderReason.REFUSED, image)).bind(lambda _: shown(image))

        return load_image(self.path, self.settings, use=packed if self.packed else shown, check_existing=not self.packed, scope=scope.to_optional())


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
            return self.image.identity.map(lambda identity: OwnershipTag.read(namespace, live).bind(lambda mark: mark.content) == Some(identity))

        return shown_image(live).map(lambda image: self.image.matches(image, namespace)).default_with(empty)

    @override
    def apply(self, live: bpy.types.Node, namespace: str, scope: Option[ExitStack], rollback: ExitStack, /) -> Outcome[None]:
        def shown(identity: ContentHash, image: Option[bpy.types.Image]) -> Outcome[None]:
            stamp = Some(identity) if image.is_none() else NOTHING
            return show_image(live, image.to_optional(), rollback).bind(lambda _: stamped_mark(namespace, live, stamp))

        return combined(self.image.identity, self.image.acquire(namespace, scope=scope.to_optional())).bind(shown)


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
            members, content = {**members, "image": IdName.of(image)}, NOTHING
        case Path():
            content = Some(FileImage(path=image, settings=ImageSettings() if settings is None else settings))
        case FileImage():
            content = Some(image if settings is None else msgspec.structs.replace(image, settings=settings))
        case GeneratedImage():
            content = Some(GeneratedImageSettings(image=image if settings is None else msgspec.structs.replace(image, settings=settings)))
    inputs = () if coordinates is None else (("Vector", coordinates),)
    return Expr(kind=bpy.types.ShaderNodeTexImage, inputs=inputs, members=members, content=content, socket=0, socket_type=bpy.types.NodeSocketColor)


def image_holder(live: bpy.types.Node, /) -> Outcome[tuple[BpyStruct, RnaPath]]:
    """Finds what holds a node's image: a property of the node, or the `Image` input of a Geometry Nodes one."""
    return Ok((live, ("image",))) if "image" in live.bl_rna.properties else socket_at(live.inputs, "Image").map(lambda socket: (socket, ("default_value",)))


def shown_image(live: bpy.types.Node, /) -> Option[bpy.types.Image]:
    """Reads the image a node shows."""
    return image_holder(live).to_option().bind(lambda held: struct_at(*held, bpy.types.Image))


def show_image(live: bpy.types.Node, image: bpy.types.Image | None, rollback: ExitStack, /) -> Outcome[bool]:
    """Gives a node an image, which a rollback takes back."""
    return image_holder(live).bind(lambda held: written_member(rollback, lambda: image_holder(live).map(lambda found: found[0]), held[1], image))


def framed_holder(live: bpy.types.Node) -> Outcome[bpy.types.ImageUser | bpy.types.CompositorNodeImage | bpy.types.CompositorNodeCryptomatteV2]:
    """Finds the frame controls of an image node, which compositor nodes hold themselves."""
    return Ok(live) if isinstance(live, bpy.types.CompositorNodeImage | bpy.types.CompositorNodeCryptomatteV2) else find_struct(live, bpy.types.ImageUser)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FileImage", "GeneratedImageSettings", "ImageFrames", "framed_holder", "image_texture"]
