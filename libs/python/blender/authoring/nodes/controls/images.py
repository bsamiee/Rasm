"""Bind color-managed images and frame settings to Blender nodes."""

from contextlib import ExitStack
from functools import partial
from itertools import chain
from pathlib import Path
from typing import override

import bpy
from expression import NOTHING, Ok, Option, Some
from expression.extra.result import catch
import msgspec.structs

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.ownership import OwnershipTag
from rasm.datablocks.rna.availability import find_struct
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.structs import struct_at
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import differing
from rasm.image_data.generated import GeneratedImage
from rasm.image_data.images import load_image
from rasm.image_data.settings import ImageSettings
from rasm.nodes.graphs.content import NodeSettings, stamped_mark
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
    def members(self) -> dict[RnaPath, Value]:
        """Frame settings by their native member path."""
        return {(name,): value for name, value in msgspec.structs.asdict(self).items()}


class Loaded(NodeSettings, frozen=True, kw_only=True):
    """File, movie, sequence, or tiled image a node shows."""

    path: Path | str
    settings: ImageSettings = ImageSettings()
    frames: Option[ImageFrames] = NOTHING
    packed: bool = False

    @override
    def holds(self, live: bpy.types.Node, namespace: str, /) -> Outcome[bool]:
        def shown(image: bpy.types.Image) -> Outcome[bool]:
            return self.settings.matches(image, str(self.path)).map(lambda same: same and (not self.packed or image.packed_file is not None))

        frames = self.frames.map(lambda want: framed_holder(live).map(lambda user: not differing(user, want.members))).default_value(Ok(True))
        image = struct_at(live, ("image",), bpy.types.Image)
        return combined(frames, image.map(shown).default_value(Ok(False))).map(lambda framed, read: framed and read)

    @override
    def apply(self, live: bpy.types.Node, namespace: str, scope: Option[ExitStack], rollback: ExitStack, /) -> Outcome[None]:
        def shown(image: bpy.types.Image) -> Outcome[None]:
            frames = (written_member(rollback, partial(framed_holder, live), path, value) for want in self.frames.to_list() for path, value in want.members.items())
            return applied_changes(chain((written_member(rollback, partial(Ok, live), ("image",), image),), frames)).map(lambda _: None)

        def packed(image: bpy.types.Image) -> Outcome[None]:
            return catch(image.pack, exception=RuntimeError)().map_error(partial(Fault.of, BlenderReason.REFUSED, image)).bind(lambda _: shown(image))

        return load_image(self.path, self.settings, use=packed if self.packed else shown, check_existing=not self.packed, scope=scope.to_optional())


class Generated(GeneratedImage, NodeSettings, frozen=True, kw_only=True, eq=False):
    """Computed image a node shows, none where there are no pixels."""

    @property
    @override
    def digest_form(self) -> object:
        """The declaration of the image, which holds without its pixels."""
        return self.declaration

    @override
    def holds(self, live: bpy.types.Node, namespace: str, /) -> Outcome[bool]:
        def empty() -> Outcome[bool]:
            return self.identity.map(lambda identity: OwnershipTag.read(namespace, live).bind(lambda mark: mark.content) == Some(identity))

        return struct_at(live, ("image",), bpy.types.Image).map(lambda image: self.matches(image, namespace)).default_with(empty)

    @override
    def apply(self, live: bpy.types.Node, namespace: str, scope: Option[ExitStack], rollback: ExitStack, /) -> Outcome[None]:
        def shown(identity: ContentHash, image: Option[bpy.types.Image]) -> Outcome[None]:
            stamp = Some(identity) if image.is_none() else NOTHING
            return written_member(rollback, partial(Ok, live), ("image",), image.to_optional()).bind(lambda _: stamped_mark(namespace, live, stamp))

        return combined(self.identity, self.acquire(namespace, scope=scope.to_optional())).bind(shown)


# --- [OPERATIONS] -----------------------------------------------------------------------


def framed_holder(live: bpy.types.Node) -> Outcome[bpy.types.ImageUser | bpy.types.CompositorNodeImage | bpy.types.CompositorNodeCryptomatteV2]:
    """Finds the frame controls of an image node, which compositor nodes hold themselves."""
    return Ok(live) if isinstance(live, bpy.types.CompositorNodeImage | bpy.types.CompositorNodeCryptomatteV2) else find_struct(live, bpy.types.ImageUser)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Generated", "ImageFrames", "Loaded", "framed_holder"]
