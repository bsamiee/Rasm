"""Texture sets of baked materials, packed as other programs read them."""

from collections.abc import Mapping
from functools import cache
from pathlib import Path

from expression import Ok
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.rasters.color.processors import space_processor
from rasm.rasters.files.formats import Depth, Storage
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import accumulated, Outcome
from rasm.textures.materials.listing import found
from rasm.textures.materials.maps import MaterialMaps

# --- [TYPES] ----------------------------------------------------------------------------


class PackedFile(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """One file of a set: per channel the exchange name of a property with its lane, a leading minus taking the value from its other end."""

    suffix: str
    channels: tuple[str, ...]
    color: bool = False
    depth: str = Depth.UINT8.name

    def packed(self, maps: MaterialMaps, /) -> NDArray[numpy.float32]:
        """Stacks the channels as shares of their limits, colors as they are and an unlimited one over the span it takes."""

        def lane(address: str, /) -> NDArray[numpy.float32]:
            name, _, index = address.removeprefix("-").partition(".")
            least, most = (0.0, 1.0) if self.color else limits(maps, name)
            share = numpy.clip((maps[name][..., int(index or 0)] - least) / ((most - least) or 1.0), 0.0, 1.0)
            return 1.0 - share if address.startswith("-") else share

        return numpy.dstack(numpy.broadcast_arrays(*map(lane, self.channels))).astype(numpy.float32)


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def profiles() -> Mapping[str, tuple[PackedFile, ...]]:
    """Reads the files each program expects, by its name."""
    return msgspec.json.decode(Path(__file__).with_name("profiles.json").read_bytes(), type=dict[str, tuple[PackedFile, ...]])


def properties(profile: str, /) -> tuple[str, ...]:
    """Names the properties a profile reads, for the `channels` of a bake."""
    return tuple(dict.fromkeys(address.removeprefix("-").partition(".")[0] for file in found(profiles(), profile, "profiles") for address in file.channels))


def limits(maps: MaterialMaps, name: str, /) -> tuple[float, float]:
    """Returns what black and white of a property stand for: its listed limits, or the least and most it takes where it has none, as a height in meters."""
    channel, open_end = maps.listing.channels[name], float(numpy.finfo(numpy.float32).max)
    match channel.least, channel.most:
        case float() | int() as least, float() | int() as most if max(abs(least), abs(most)) < open_end:
            return least, most
        case _:
            return float(maps[name].min()), float(maps[name].max())


def exported(maps: MaterialMaps, folder: Path, stem: str, profile: str, /) -> Outcome[tuple[Path, ...]]:
    """Writes the files of a profile, colors in sRGB and data as stored, each header stating what black and white of its properties stand for.

    Returns:
        Written paths in the order of the profile, or every fault of the writers.
    """
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("cg-config-latest")

    def written(file: PackedFile, /) -> Outcome[Path]:
        pixels = file.packed(maps)
        rows, columns, lanes = pixels.shape
        header = OpenImageIO.ImageSpec(columns, rows, lanes, OpenImageIO.FLOAT)
        spans = (
            {}
            if file.color
            else {f"material:{name}": msgspec.json.encode(limits(maps, name)).decode() for name in dict.fromkeys(address.removeprefix("-").partition(".")[0] for address in file.channels)}
        )
        image = ImageFile(pixels=pixels, colorspace="lin_rec709" if file.color else PyOpenColorIO.ROLE_DATA, header=header)
        shown = space_processor(config, "lin_rec709", "srgb_tx").map(lambda cpu: image.transformed(cpu, "srgb_tx", straight=True)) if file.color else Ok(image)
        path = folder / f"{stem}_{file.suffix}.png"
        return shown.bind(lambda held: held.written(path, Storage(depth=Depth[file.depth]), spans, config, straight=True))

    return accumulated(map(written, found(profiles(), profile, "profiles")))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PackedFile", "exported", "limits", "profiles", "properties"]
