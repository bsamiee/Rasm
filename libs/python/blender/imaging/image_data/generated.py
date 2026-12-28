"""Images a program computes."""

from collections.abc import Callable
from contextlib import ExitStack
from functools import partial

import bpy
from expression import NOTHING, Ok, Option, option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.ownership import Ownership, OwnershipTag
from rasm.image_data.pixels import write_pixels
from rasm.image_data.settings import ImageSettings
from rasm.rasters.color.processors import called
from rasm.records.faults import Outcome
from rasm.records.hashes import content_hash, ContentHash

# --- [TYPES] ----------------------------------------------------------------------------


class GeneratedImage(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Image a program computes, only when no image of the file holds its pixels yet.

    `content` identifies the pixels without computing them. `pixels` returns associated color rows top first, or `NOTHING` when there is nothing to show.

    A `packed` image is stored in the file. One that is not keeps its pixels in memory alone, where Blender's cleanup skips them as unsaved changes. Opening the saved file,
    copying the image or changing its color space loses them, and `acquire` then fills the same image again.
    """

    ownership: Ownership[bpy.types.Image]
    name: str
    content: ContentHash
    pixels: Callable[[], Outcome[Option[NDArray[numpy.float32]]]]
    settings: ImageSettings = ImageSettings()
    packed: bool = True

    @property
    def declaration(self) -> object:
        """What tells this image from another, for a hash of what holds it."""
        return (self.ownership.key, self.content, self.name, self.settings)

    @property
    def identity(self) -> Outcome[ContentHash]:
        """Hash of the declaration and the color configuration that reads it, as stored on the image."""
        config = called(PyOpenColorIO.GetCurrentConfig, self.name)
        return config.bind(lambda active: called(active.getCacheID, self.name)).map(lambda cache: content_hash(GeneratedImage, self.declaration, cache))

    def matches(self, image: bpy.types.Image, namespace: str, /, *, source: bpy.types.ID | None = None) -> Outcome[bool]:
        """Whether `acquire` would return this image as it is, its pixels still held."""
        ready = image.packed_file is not None or (image.is_dirty and not self.packed)
        return self.identity.map(
            lambda identity: ready and self.ownership.tag(namespace, image) == Some(OwnershipTag(key=self.ownership.key, source=option.of_optional(source), content=Some(identity)))
        )

    def acquire(self, namespace: str, /, *, source: bpy.types.ID | None = None, scope: ExitStack | None = None) -> Outcome[Option[bpy.types.Image]]:
        """Returns the image held for this content, its pixels computed where it is new or lost them, `NOTHING` when there are none.

        `source` is the data-block the image serves, and `scope` removes a new image when it unwinds.
        """
        served = option.of_optional(source)

        def stored(image: bpy.types.Image) -> Outcome[bpy.types.Image]:
            return bpy_call(image, image.pack).map(lambda _: image) if self.packed and image.packed_file is None else Ok(image)

        def filled(values: NDArray[numpy.float32], image: bpy.types.Image) -> Outcome[bpy.types.Image]:
            blank = bpy_call(image, setattr, image, "source", "GENERATED")
            return blank.bind(lambda _: self.settings.apply(image)).bind(lambda _: write_pixels(image, values)).bind(lambda _: stored(image))

        def made(identity: ContentHash, values: NDArray[numpy.float32]) -> Outcome[bpy.types.Image]:
            height, width, channels = values.shape
            image = bpy_call(self.name, bpy.data.images.new, self.name, width, height, alpha=channels == 4, float_buffer=True)
            return image.bind(lambda new: self.ownership.adopt(namespace, new, filled=partial(filled, values), scope=option.of_optional(scope), source=served, content=Some(identity)))

        def acquired(identity: ContentHash) -> Outcome[Option[bpy.types.Image]]:
            held = self.ownership.reuse(namespace, source=served, content=Some(identity)).to_optional()
            if held is not None and (held.packed_file is not None or held.is_dirty):
                return stored(held).map(Some)
            fill = partial(made, identity) if held is None else partial(filled, image=held)
            return self.pixels().bind(lambda values: values.map(lambda rows: fill(rows).map(Some)).default_value(Ok(NOTHING)))

        return self.identity.bind(acquired)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["GeneratedImage"]
