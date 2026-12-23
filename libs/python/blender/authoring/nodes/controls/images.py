"""Bind color-managed images and frame settings to Blender nodes."""

from abc import abstractmethod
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
from rasm.datablocks.ids.blocks import retained
from rasm.datablocks.ids.marks import Mark
from rasm.datablocks.ids.ownership import Ownership
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.edits import assigned
from rasm.datablocks.rna.paths import RnaPath, struct_at
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import differing
from rasm.image_data.sources.files import acquired, loaded
from rasm.image_data.sources.generated import acquire_generated, generated_identity
from rasm.image_data.sources.tags import image_tag, Tag
from rasm.nodes.graphs.content import NodeSettings, stamped_mark
from rasm.nodes.trees.writes import written_member
from rasm.records.faults import Fault, Outcome, paired, Reason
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


class ImageContent(NodeSettings, frozen=True, kw_only=True):
    """Image attachment with separate lifetimes for its assignment and acquired ID."""

    @override
    def write(self, live: bpy.types.Node, namespace: str, /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[None]:
        with ExitStack() as resources, ExitStack() as rollback:
            result = self.apply(live, namespace, Some(resources), rollback)
            return retained(retained(result, rollback), resources, scope)

    @abstractmethod
    @override
    def apply(self, live: bpy.types.Node, namespace: str, scope: Option[ExitStack], rollback: ExitStack, /) -> Outcome[None]:
        """Bind an image, retaining prior node settings for rollback."""


class Loaded(ImageContent, frozen=True, kw_only=True):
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
        def assigned_image(image: bpy.types.Image) -> Outcome[None]:
            def framed(want: ImageFrames) -> Outcome[None]:
                def remember(user: bpy.types.ImageUser | bpy.types.CompositorNodeImage) -> None:
                    previous = {path: descriptor.read(owner) for path in want.members for owner, descriptor in Descriptor.located(user, path).to_option().to_list()}
                    rollback.callback(lambda: framed_holder(live).bind(lambda holder: assigned(holder, previous)))

                return (
                    framed_holder(live)
                    .map(remember)
                    .bind(lambda _: written_member(rollback, lambda: Ok(live), ("image",), image))
                    .bind(lambda _: framed_holder(live).bind(lambda user: assigned(user, want.members)))
                )

            return self.frames.map(framed).default_with(lambda: written_member(rollback, lambda: Ok(live), ("image",), image).map(lambda _: None))

        def packed(image: bpy.types.Image) -> Outcome[None]:
            return catch(image.pack, exception=RuntimeError)().map_error(partial(Fault.of, HostReason.REFUSED, image)).bind(lambda _: assigned_image(image))

        def read(tag: Tag) -> Outcome[None]:
            path = str(self.path)
            return acquired(path, tag, packed, scope=scope) if self.packed else loaded(path, tag, use=assigned_image, scope=scope)

        return image_tag(self.tag).bind(read)


class Generated(ImageContent, frozen=True, kw_only=True, eq=False):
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

    def acquire(self, namespace: str, *, of: Option[bpy.types.ID] = NOTHING, scope: Option[ExitStack] = NOTHING) -> Outcome[Option[bpy.types.Image]]:
        """Acquire the cached or newly packed image. A missing plane yields Nothing."""
        return generated_identity(type(self), self.digest_form, self.name).bind(lambda resolved: self._acquire(namespace, resolved, of=of, scope=scope))

    def _acquire(
        self, namespace: str, resolved: tuple[PyOpenColorIO.Config, ContentHash], /, *, of: Option[bpy.types.ID] = NOTHING, scope: Option[ExitStack] = NOTHING
    ) -> Outcome[Option[bpy.types.Image]]:
        config, content = resolved
        return acquire_generated(self.ownership, namespace, config, content, self.name, self.plane, self.tag, of=of, scope=scope)

    @override
    def holds(self, live: bpy.types.Node, namespace: str, /) -> Outcome[bool]:
        image = struct_at(live, ("image",), bpy.types.Image)
        return generated_identity(type(self), self.digest_form, self.name).map(
            lambda resolved: image.map(lambda held: Mark.read(namespace, held) == Some(Mark(key=self.ownership.key, content=Some(resolved[1])))).default_with(
                lambda: Mark.read(namespace, live).bind(lambda mark: mark.content) == Some(resolved[1])
            )
        )

    @override
    def apply(self, live: bpy.types.Node, namespace: str, scope: Option[ExitStack], rollback: ExitStack, /) -> Outcome[None]:
        return generated_identity(type(self), self.digest_form, self.name).bind(
            lambda resolved: self._acquire(namespace, resolved, scope=scope).bind(
                lambda image: written_member(rollback, lambda: Ok(live), ("image",), image.to_optional()).bind(
                    lambda _: stamped_mark(namespace, live, Some(resolved[1]) if image.is_none() else NOTHING)
                )
            )
        )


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

__all__ = ["Generated", "ImageContent", "ImageFrames", "Loaded", "framed_holder"]
