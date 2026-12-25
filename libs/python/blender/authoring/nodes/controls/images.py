"""Bind color-managed images and frame settings to Blender nodes."""

from collections.abc import Callable
from contextlib import ExitStack
from functools import partial
from pathlib import Path
from typing import override

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from expression.extra.result import catch
import msgspec.structs
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.datablocks.errors import HostReason
from rasm.datablocks.ids.marks import Mark
from rasm.datablocks.ids.ownership import Ownership
from rasm.datablocks.rna.paths import RnaPath, struct_at
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import differing
from rasm.image_data.sources.files import acquired, loaded
from rasm.image_data.sources.generated import acquire_generated, generated_identity
from rasm.image_data.sources.tags import image_tag, Tag
from rasm.nodes.graphs.content import NodeSettings, stamped_mark
from rasm.nodes.trees.writes import applied_changes, written_member
from rasm.records.faults import Fault, joined, Outcome, paired, Reason
from rasm.records.stores import ContentHash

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
    tag: Tag = Tag()
    frames: Option[ImageFrames] = NOTHING
    packed: bool = False

    @override
    def holds(self, live: bpy.types.Node, namespace: str, /) -> Outcome[bool]:
        def shown(image: bpy.types.Image) -> Outcome[bool]:
            def matches(tag: Tag) -> bool:
                return tag.matches(image, str(self.path)) and (not self.packed or image.packed_file is not None)

            return image_tag(self.tag).map(matches)

        frames = self.frames.map(lambda want: framed_holder(live).map(lambda user: not differing(user, want.members))).default_value(Ok(True))
        return paired(frames, struct_at(live, ("image",), bpy.types.Image).map(shown).default_value(Ok(False))).map(all)

    @override
    def apply(self, live: bpy.types.Node, namespace: str, scope: Option[ExitStack], rollback: ExitStack, /) -> Outcome[None]:
        def framed(_: object) -> Outcome[bool]:
            return applied_changes(written_member(rollback, partial(framed_holder, live), path, value) for want in self.frames.to_list() for path, value in want.members.items())

        def shown(image: bpy.types.Image) -> Outcome[None]:
            """Sets the frames on both sides of the image, which can reset them, so a rollback ends on the prior ones."""
            return framed(image).bind(lambda _: written_member(rollback, partial(Ok, live), ("image",), image)).bind(framed).map(lambda _: None)

        def packed(image: bpy.types.Image) -> Outcome[None]:
            return catch(image.pack, exception=RuntimeError)().map_error(partial(Fault.of, HostReason.REFUSED, image)).bind(lambda _: shown(image))

        path = str(self.path)
        return image_tag(self.tag).bind(lambda tag: acquired(path, tag, packed, scope=scope) if self.packed else loaded(path, tag, use=shown, scope=scope))


class Generated(NodeSettings, frozen=True, kw_only=True, eq=False):
    """Lazy image plane with ownership and an OCIO-aware content identity."""

    ownership: Ownership[bpy.types.Image]
    content: ContentHash
    name: str
    plane: Callable[[], Outcome[Option[NDArray[numpy.float32]]]]
    tag: Tag = Tag()

    @property
    @override
    def digest_form(self) -> object:
        """Declaration identity without evaluating the plane."""
        return (self.ownership.key, self.content, self.name, self.tag)

    @property
    def identity(self) -> Outcome[tuple[PyOpenColorIO.Config, ContentHash]]:
        """Color configuration beside the hash of the declaration read through it."""
        return generated_identity(type(self), self.digest_form, self.name)

    def acquire(self, namespace: str, *, of: Option[bpy.types.ID] = NOTHING, scope: Option[ExitStack] = NOTHING) -> Outcome[Option[bpy.types.Image]]:
        """Acquire the cached or newly packed image. A missing plane yields Nothing."""
        return self.identity.bind(lambda resolved: acquire_generated(self.ownership, namespace, *resolved, self.name, self.plane, self.tag, of=of, scope=scope))

    @override
    def holds(self, live: bpy.types.Node, namespace: str, /) -> Outcome[bool]:
        def held(resolved: tuple[PyOpenColorIO.Config, ContentHash]) -> bool:
            wanted = Mark(key=self.ownership.key, content=Some(resolved[1]))
            image = struct_at(live, ("image",), bpy.types.Image)
            return image.map(lambda shown: Mark.read(namespace, shown) == Some(wanted)).default_with(lambda: Mark.read(namespace, live).bind(lambda mark: mark.content) == wanted.content)

        return self.identity.map(held)

    @override
    def apply(self, live: bpy.types.Node, namespace: str, scope: Option[ExitStack], rollback: ExitStack, /) -> Outcome[None]:
        def shown(resolved: tuple[PyOpenColorIO.Config, ContentHash], image: Option[bpy.types.Image]) -> Outcome[None]:
            stamp = Some(resolved[1]) if image.is_none() else NOTHING
            return written_member(rollback, partial(Ok, live), ("image",), image.to_optional()).bind(lambda _: stamped_mark(namespace, live, stamp))

        return joined(shown, self.identity, self.acquire(namespace, scope=scope))


# --- [OPERATIONS] -----------------------------------------------------------------------


def framed_holder(live: bpy.types.Node) -> Outcome[bpy.types.ImageUser | bpy.types.CompositorNodeImage]:
    """Find the native frame controls of an image node."""
    match live:
        case bpy.types.CompositorNodeImage():
            return Ok(live)
        case bpy.types.ShaderNodeTexImage() | bpy.types.ShaderNodeTexEnvironment():
            return Ok(live.image_user)
        case _:
            return Error(Fault.of(Reason.ABSENT, live, member="image_user"))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Generated", "ImageFrames", "Loaded", "framed_holder"]
