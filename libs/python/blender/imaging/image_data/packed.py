"""Pictures a blend file holds itself, as files another one can pack."""

from contextlib import ExitStack
from functools import cached_property
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import ClassVar, Self

import bpy
from expression import Ok
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.blocks import build_id
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.writes import write
from rasm.image_data.images import buffer_space
from rasm.image_data.pixels import read_pixels
from rasm.image_data.settings import ImageSettings, portable_space
from rasm.rasters.files.buffers import Depth
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import combined, Outcome
from rasm.records.files import read_with
from rasm.records.hashes import content_hash, ContentHash
from rasm.records.structs import Case

# --- [TYPES] ----------------------------------------------------------------------------


class PackedImage(Case, frozen=True, dict=True, forbid_unknown_fields=True):
    """A picture a blend file holds itself, as the file another one packs. `block` names it where it comes from."""

    id_type: ClassVar[str] = bpy.types.Image.__name__

    block: IdName
    data: bytes
    settings: ImageSettings

    @classmethod
    def of(cls, image: bpy.types.Image, /) -> Outcome[Self]:
        """Reads an image as it was packed, or its pixels where Blender made it or somebody painted on it, in a file of their depth. One of several tiles gives the first.

        Returns:
            The picture, or the fault of an image without pixels.
        """
        name, settings = IdName.of(image), msgspec.structs.replace(ImageSettings.of(image), source=None)
        tiles = ((held.tile_number, file) for held in image.packed_files if (file := held.packed_file) is not None)
        _, packed = min(tiles, key=lambda tile: tile[0], default=(0, None))
        if packed is not None and not image.is_dirty:
            return Ok(cls(block=name, data=bytes(packed.data), settings=settings))
        config, floats = PyOpenColorIO.GetCurrentConfig(), image.is_float
        association = image.alpha_mode if image.alpha_mode in {"CHANNEL_PACKED", "NONE"} else "PREMUL" if floats else "STRAIGHT"

        def filed(space: PyOpenColorIO.ColorSpace, values: NDArray[numpy.float32]) -> Outcome[Self]:
            read = msgspec.structs.replace(settings, colorspace=portable_space(space.getName(), space.getInteropID()), alpha_mode=association)
            file, storage = ImageFile(pixels=numpy.ascontiguousarray(values), colorspace=space.getName()), Storage(depth=Depth.FLOAT if floats else Depth.UINT8)
            with TemporaryDirectory(dir=bpy.app.tempdir) as folder:
                wrote = file.written(Path(folder, "picture.exr" if floats else "picture.png"), storage, {}, config, straight=not floats)
                return wrote.bind(lambda path: read_with(Path.read_bytes, path)).map(lambda data: cls(block=name, data=data, settings=read))

        return combined(buffer_space(image, config), read_pixels(image)).bind(filed)

    @cached_property
    def identity(self) -> ContentHash:
        """Hash of what the picture shows, whatever its name."""
        return content_hash(PackedImage, self.data, self.settings)

    def found(self) -> Outcome[bpy.types.Image | None]:
        """Returns the image of the open file that packs this picture and reads it alike, `None` where there is none."""
        alike = (
            (held, self.settings.matches(held))
            for held in bpy.data.images
            if held.source == "FILE" and held.library is None and not held.is_dirty and (packed := held.packed_file) is not None and packed.size == len(self.data) and bytes(packed.data) == self.data
        )
        return next((same.map(lambda _, image=held: image) for held, same in alike if same != Ok(False)), Ok(None))

    def placed(self, *, scope: ExitStack | None = None) -> Outcome[bpy.types.Image]:
        """Returns the image `found` does, else a new one with the picture packed, which the scope removes."""

        def filled(image: bpy.types.Image) -> Outcome[bpy.types.Image]:
            packed = bpy_call(image, image.pack, data=self.data, data_len=len(self.data)).bind(lambda _: write(image, {"source": "FILE"}))
            return packed.bind(lambda _: self.settings.apply(image)).map(lambda _: image)

        return self.found().bind(lambda held: Ok(held) if held is not None else build_id(bpy_call(self.block.name, bpy.data.images.new, self.block.name, 1, 1), filled, scope))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PackedImage"]
