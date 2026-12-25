"""Baked surface properties over a raster, extended past their charts and exchanged as OpenEXR."""

from collections import Counter
from collections.abc import Iterable, Mapping
from itertools import chain
import math
from pathlib import Path
from types import MappingProxyType
from typing import Final, Self

from expression import Error, Ok
from expression.extra.result import catch
import msgspec
import numpy
from scipy.ndimage import distance_transform_edt

from rasm.rasters.files.formats import Storage
from rasm.rasters.files.multilayer import Layer, Multilayer, Pass, PassRole
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.textures.materials.listing import Channel, Listing, Plane

# --- [VALUES] ---------------------------------------------------------------------------

COVERAGE: Final = "coverage"
_UNIFORM: Final = "material:texel"

# --- [TYPES] ----------------------------------------------------------------------------


class MaterialMaps(msgspec.Struct, frozen=True, eq=False):
    """Top-first `(rows, columns, lanes)` values by the exchange name of a listed property, `(1, 1, lanes)` where one value holds everywhere."""

    listing: Listing
    values: Mapping[str, Plane]

    def __getitem__(self, name: str, /) -> Plane:
        """Returns the property's values, those of an untouched surface where the maps hold none."""
        return self.values[name] if name in self.values else numpy.array([[self.listing.channels[name].unformed]], numpy.float32)

    @property
    def varying(self) -> Mapping[str, Plane]:
        """Properties that differ between texels."""
        return {name: values for name, values in self.values.items() if values.shape[:2] != (1, 1)}

    @classmethod
    def of(cls, listing: Listing, values: Iterable[tuple[str, Plane]], /) -> Self:
        """Takes planes one after the other and keeps one texel of every property that is the same everywhere."""
        return cls(listing, {name: plane[:1, :1].copy() if (plane == plane[0, 0]).all() else plane for name, plane in values})

    @classmethod
    def read(cls, path: Path, listing: Listing, /) -> Outcome[Self]:
        """Reads the layers named for listed properties on a shared display window, with the uniform properties of the header."""

        def decoded(file: Multilayer, /) -> Outcome[Self]:
            def named(layer: Layer, /) -> str:
                spec = file.parts[layer.part]
                return layer.name or spec.get_string_attribute("oiio:subimagename") or spec.get_string_attribute("name")

            layers = tuple((name, layer) for layer in file.layers if (name := named(layer)) in listing.channels)
            repeated = tuple(name for name, count in Counter(name for name, _ in layers).items() if count > 1)

            def stated(uniform: dict[str, tuple[float, ...]], /) -> Outcome[dict[str, Plane]]:
                strangers = tuple(name for name, lanes in uniform.items() if name not in listing.channels or len(lanes) != listing.channels[name].lanes)
                return Error(Fault.of(Reason.OUTSIDE, path, strangers, member=_UNIFORM)) if strangers else Ok({name: numpy.array([[lanes]], numpy.float32) for name, lanes in uniform.items()})

            uniform = (
                catch(msgspec.json.Decoder(dict[str, tuple[float, ...]]).decode, exception=msgspec.DecodeError)(file.parts[0].get_string_attribute(_UNIFORM, "{}"))
                .map_error(lambda error: Fault.of(Reason.INVALID, path, error, member=_UNIFORM))
                .bind(stated)
            )
            planes = file.display_planes(tuple((layer.part, layer.qualified(lane)) for lane in _lanes(listing.channels[name])) for name, layer in layers)
            held = combined(lambda whole, read: cls.of(listing, chain(whole.items(), zip((name for name, _ in layers), read, strict=True))), uniform, planes)
            return Error(Fault.of(Reason.UNMET, path, repeated, member="one layer for each property")) if repeated else held

        return Multilayer.read(path).bind(decoded)

    def written(self, path: Path, /, *, metadata: Mapping[str, str] = MappingProxyType({})) -> Outcome[Path]:
        """Publishes one lossless part per varying property, the uniform ones as text in every header."""
        stored = self.listing.stored
        planes = {name: plane for name, plane in self.values.items() if name in stored or self.listing.channels[name].derived}
        layers = {name: plane for name, plane in planes.items() if name in self.varying} or dict(tuple(planes.items())[:1])
        rows, columns = next(iter(layers.values())).shape[:2]
        uniform = {name: self[name][0, 0].tolist() for name in stored if name not in layers}
        parts = tuple((Pass(layer=name, channels=_lanes(self.listing.channels[name]), role=PassRole.DATA),) for name in layers)
        return Multilayer.written(path, parts, Storage(), (columns, rows), {**metadata, _UNIFORM: msgspec.json.encode(uniform).decode()}, lambda part: Ok(layers[part.layer]))

    def extended(self, texels: float = math.inf, /, *, periodic: tuple[bool, bool] = (False, False)) -> Self:
        """Extends covered texels by distance, with optional row and column wrapping, leaving coverage as baked."""
        covered = self[COVERAGE][..., 0] > 0.0
        if texels <= 0 or covered.all() or not covered.any():
            return self
        padding = tuple(min(size // 2, math.ceil(texels)) if wrap and math.isfinite(texels) else size // 2 * wrap for size, wrap in zip(covered.shape, periodic, strict=True))
        window = tuple(slice(pad, pad + size) for pad, size in zip(padding, covered.shape, strict=True))
        distances, nearest = distance_transform_edt(numpy.pad(~covered, tuple((pad, pad) for pad in padding), mode="wrap"), return_indices=True)
        within = distances[window] <= texels
        rows, columns = (
            numpy.where(within, (indices[window] - pad) % size, own)
            for indices, pad, size, own in zip(nearest, padding, covered.shape, numpy.indices(covered.shape, dtype=nearest.dtype, sparse=True), strict=True)
        )
        return msgspec.structs.replace(self, values={**self.values, **{name: values[rows, columns] for name, values in self.varying.items() if name != COVERAGE}})


# --- [OPERATIONS] -----------------------------------------------------------------------


def _lanes(channel: Channel, /) -> tuple[str, ...]:
    return tuple(("RGBA" if channel.color else "XYZW")[: channel.lanes])


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["COVERAGE", "MaterialMaps"]
