"""Color-managed image content attached to native Blender nodes."""

from collections.abc import Callable
from functools import partial
from pathlib import Path
from typing import override

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from expression.extra.result import catch
import msgspec
import msgspec.structs
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.imaging.color.processors import called, color_space
from rasm.records.faults import Fault, Outcome, paired, Reason
from rasm.records.stores import content_hash, ContentHash

from ..data.ids.images import filled, loaded, Tag
from ..data.ids.ownership import kept_block, Mark, Ownership
from ..data.lifecycle.identity import Identity
from ..data.rna.descriptors import differing, Value, written
from ..data.rna.paths import RnaPath, struct_at
from ..data.rna.snapshots import assigned
from ..errors import HostReason
from .content import Content, stamped_mark


class ImageFrames(msgspec.Struct, frozen=True, kw_only=True):
    """Frame window of image users and compositor image nodes, each field the member it writes."""

    frame_start: int
    frame_duration: int
    frame_offset: int

    @property
    def members(self) -> dict[RnaPath, Value]:
        """Frame fields by the member path each writes."""
        return {(name,): value for name, value in msgspec.structs.asdict(self).items()}


def image_tag(tag: Tag) -> Outcome[Tag]:
    """Resolves OCIO roles, aliases and interop identifiers to the canonical name Blender stores on an image."""
    return tag.space.map(
        lambda name: called(PyOpenColorIO.GetCurrentConfig, name).bind(lambda config: color_space(config, name)).map(lambda space: msgspec.structs.replace(tag, space=Some(space.getName())))
    ).default_value(Ok(tag))


class Loaded(Content, frozen=True, kw_only=True):
    """Image file or sequence a node shows."""

    path: Path
    tag: Tag = Tag()
    frames: Option[ImageFrames] = NOTHING

    @override
    def holds(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[bool]:
        def shown(image: bpy.types.Image) -> Outcome[bool]:
            path = Path(bpy.path.abspath(image.filepath, library=image.library)).resolve()
            return image_tag(self.tag).map(lambda tag: path == Path(bpy.path.abspath(str(self.path))).resolve() and not differing(image, tag.members()))

        return paired(
            self.frames.map(lambda want: framed_holder(live).map(lambda user: not differing(user, want.members))).default_value(Ok(True)),
            struct_at(live, ("image",), bpy.types.Image).map(shown).default_value(Ok(False)),
        ).map(all)

    @override
    def write(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[None]:
        return (
            image_tag(self.tag)
            .bind(partial(loaded, str(self.path)))
            .bind(lambda image: written(live, ("image",), image))
            .bind(lambda _: self.frames.map(lambda want: framed_holder(live).bind(lambda user: assigned(user, want.members))).default_value(Ok(None)))
        )


class Generated(Content, frozen=True, kw_only=True, eq=False):
    """Packed image generated from a plane, built once per content hash and owned for one purpose."""

    ownership: Ownership[bpy.types.Image]
    content: ContentHash
    name: str
    plane: Callable[[], Outcome[Option[NDArray[numpy.float32]]]]
    tag: Tag = Tag()

    def made(self, identity: Identity, *, of: Option[bpy.types.ID] = NOTHING) -> Outcome[Option[bpy.types.Image]]:
        """Reuses the equal-content image before reading the plane, else packs the plane into a new image."""
        return self.context_hash().bind(lambda digest: self.made_with(identity, digest, of))

    @property
    @override
    def digest_form(self) -> object:
        """Ownership key, content hash, name, and requested reading, without reading the plane."""
        return (self.ownership.key, self.content, self.name, self.tag)

    @override
    def holds(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[bool]:
        return self.context_hash().map(
            lambda digest: (
                struct_at(live, ("image",), bpy.types.Image)
                .map(lambda image: Mark.read(identity, image) == Some(Mark(key=self.ownership.key, content=Some(digest))))
                .default_with(lambda: Mark.read(identity, live).map(lambda mark: mark.content == Some(digest)).default_value(value=False))
            )
        )

    @override
    def write(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[None]:
        return self.context_hash().bind(
            lambda digest: self.made_with(identity, digest, NOTHING).bind(
                lambda image: written(live, ("image",), image.to_optional()).bind(lambda _: stamped_mark(identity, live, Some(digest) if image.is_none() else NOTHING))
            )
        )

    def context_hash(self) -> Outcome[ContentHash]:
        """Captures the native configuration and hashes its identity with requested content and reading."""
        return called(PyOpenColorIO.GetCurrentConfig, self.name).bind(lambda config: called(config.getCacheID, self.name).map(lambda cache: content_hash(type(self), self.digest_form, cache)))

    def made_with(self, identity: Identity, content: ContentHash, of: Option[bpy.types.ID]) -> Outcome[Option[bpy.types.Image]]:
        """Reuses or packs pixels under one captured configuration and content identity."""

        def built(values: NDArray[numpy.float32]) -> Outcome[bpy.types.Image]:
            height, width, channels = values.shape
            return kept_block(
                catch(bpy.data.images.new, exception=RuntimeError)(self.name, width, height, alpha=channels == 4, float_buffer=True).map_error(partial(Fault.of, HostReason.REFUSED, self.name)),
                lambda image: (
                    image_tag(self.tag)
                    .bind(lambda tag: tag.applied(image))
                    .bind(lambda _: filled(image, values))
                    .bind(lambda _: catch(image.pack, exception=RuntimeError)().map_error(partial(Fault.of, HostReason.REFUSED, image)))
                    .map(lambda _: image)
                ),
            )

        def owned_image(values: NDArray[numpy.float32]) -> Outcome[Option[bpy.types.Image]]:
            return built(values).bind(lambda image: self.ownership.owned(identity, image, of=of, content=Some(content))).map(Some)

        return (
            self.ownership
            .reused(identity, of=of, content=Some(content))
            .map(lambda image: Ok(Some(image)))
            .default_with(lambda: self.plane().bind(lambda values: values.map(owned_image).default_value(Ok(NOTHING))))
        )


def framed_holder(live: bpy.types.Node) -> Outcome[bpy.types.ImageUser | bpy.types.CompositorNodeImage]:
    """Frame window holder, compositor image node itself or shader image node `image_user`."""
    match live:
        case bpy.types.CompositorNodeImage():
            return Ok(live)
        case bpy.types.ShaderNodeTexImage() | bpy.types.ShaderNodeTexEnvironment():
            return Ok(live.image_user)
        case _:
            return Error(Fault.of(Reason.ABSENT, live, member="image_user"))


__all__ = ["Generated", "ImageFrames", "Loaded"]
