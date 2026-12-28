"""Lazy creation and reuse of packed images by content and color configuration."""

from collections.abc import Callable
from contextlib import ExitStack

import bpy
from expression import NOTHING, Ok, Option, Some
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.ownership import Ownership
from rasm.image_data.pixels.arrays import filled
from rasm.image_data.sources.tags import image_tag, Tag
from rasm.rasters.color.processors import called
from rasm.records.faults import Outcome
from rasm.records.hashes import content_hash, ContentHash

# --- [OPERATIONS] -----------------------------------------------------------------------


def generated_identity(scope: type[object], digest_form: object, subject: str, /) -> Outcome[tuple[PyOpenColorIO.Config, ContentHash]]:
    """Binds the content hash to the color configuration used to interpret the plane."""
    return called(PyOpenColorIO.GetCurrentConfig, subject).bind(lambda config: called(config.getCacheID, subject).map(lambda cache: (config, content_hash(scope, digest_form, cache))))


def acquire_generated(
    ownership: Ownership[bpy.types.Image],
    namespace: str,
    config: PyOpenColorIO.Config,
    content: ContentHash,
    name: str,
    plane: Callable[[], Outcome[Option[NDArray[numpy.float32]]]],
    tag: Tag,
    /,
    *,
    of: Option[bpy.types.ID] = NOTHING,
    scope: Option[ExitStack] = NOTHING,
) -> Outcome[Option[bpy.types.Image]]:
    """Reuses a matching image before asking for pixels and transfers a new image only after packing."""
    identity = Some(content)

    def owned_image(values: NDArray[numpy.float32]) -> Outcome[Option[bpy.types.Image]]:
        height, width, channels = values.shape

        def packed(image: bpy.types.Image) -> Outcome[bpy.types.Image]:
            return image_tag(tag, config).bind(lambda tag: tag.applied(image)).bind(lambda _: filled(image, values)).bind(lambda _: bpy_call(image, image.pack)).map(lambda _: image)

        return (
            bpy_call(name, bpy.data.images.new, name, width, height, alpha=channels == 4, float_buffer=True)
            .bind(lambda image: ownership.adopt(namespace, image, source=of, content=identity, filled=packed, scope=scope))
            .map(Some)
        )

    return (
        ownership.reuse(namespace, source=of, content=identity).map(lambda image: Ok(Some(image))).default_with(lambda: plane().bind(lambda values: values.map(owned_image).default_value(Ok(NOTHING))))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["acquire_generated", "generated_identity"]
