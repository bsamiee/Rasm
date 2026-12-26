"""Baked surface properties over a raster, extended past their charts and exchanged as OpenEXR."""

from collections import Counter
from collections.abc import Container, Iterable, Mapping
from itertools import chain, islice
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
from rasm.textures.materials.listing import Channel, Listing, packaged_listing, Plane

# --- [VALUES] ---------------------------------------------------------------------------

COVERAGE: Final = "coverage"
PITCH: Final = "material:texel-meters"
_UNIFORM: Final = "material:texel"
_PROPERTIES: Final = "material:properties"

# --- [TYPES] ----------------------------------------------------------------------------


class MaterialMaps(msgspec.Struct, frozen=True, eq=False):
    """Top-first `(rows, columns, lanes)` values by the exchange name of a listed property, `(1, 1, lanes)` where one value holds everywhere."""

    listing: Listing
    values: Mapping[str, Plane]
    shape: tuple[int, int] | None = None
    metadata: Mapping[str, str] = MappingProxyType({})

    @property
    def extent(self) -> tuple[int, int]:
        """Rows and columns of the bake, including a completely uniform raster."""
        return self.shape or max((plane.shape[:2] for plane in self.values.values()), default=(1, 1))

    def sampled(self, name: str, /) -> Plane | None:
        """Finds a baked property, including a lane of a packed property."""
        match self.values.get(name), self.listing.subchannels.get(name):
            case None, (parent, lanes) if parent in self.values:
                return self.values[parent][..., lanes]
            case plane, _:
                return plane

    def __getitem__(self, name: str, /) -> Plane:
        """Returns sampled values, using the untouched texel only for omitted stored properties."""
        plane = self.sampled(name)
        if plane is not None:
            return plane
        channel = self.listing.channels[name]
        if channel.derived:
            raise KeyError(name)
        return numpy.array([[channel.unformed]], numpy.float32)

    @property
    def varying(self) -> Mapping[str, Plane]:
        """Properties that differ between texels."""
        return {name: values for name, values in self.values.items() if values.shape[:2] != (1, 1)}

    @classmethod
    def of(cls, listing: Listing, values: Iterable[tuple[str, Plane]], /, *, metadata: Mapping[str, str] = MappingProxyType({})) -> Self:
        """Takes planes one after the other and keeps one texel of every property that is the same everywhere."""
        held = {name: (plane.shape[:2], plane if numpy.ptp(plane, axis=(0, 1)).any() else plane[:1, :1].copy()) for name, plane in values}
        rows, columns = numpy.broadcast_shapes((1, 1), *(extent for extent, _ in held.values()))
        return cls(listing, {name: plane for name, (_, plane) in held.items()}, (rows, columns), metadata)

    @classmethod
    def read(cls, path: Path, listing: Listing | None = None, /) -> Outcome[Self]:
        """Reads varying and uniform properties. Self-describing bakes reopen without the shader library."""

        def decoded(file: Multilayer, schema: Listing, /) -> Outcome[Self]:
            def named(layer: Layer, /) -> str:
                spec = file.parts[layer.part]
                return layer.name or spec.get_string_attribute("oiio:subimagename") or spec.get_string_attribute("name")

            layers = tuple((name, layer) for layer in file.layers if (name := named(layer)) in schema.channels)
            if not layers:
                return Error(Fault.of(Reason.ABSENT, path, member="material layers"))
            repeated = tuple(name for name, count in Counter(name for name, _ in layers).items() if count > 1)
            if repeated:
                return Error(Fault.of(Reason.UNMET, path, repeated, member="one layer for each property"))

            def stated(uniform: dict[str, tuple[float, ...]], /) -> Outcome[dict[str, Plane]]:
                strangers = tuple(name for name, lanes in uniform.items() if name not in schema.channels or len(lanes) != schema.channels[name].lanes)
                return Error(Fault.of(Reason.OUTSIDE, path, strangers, member=_UNIFORM)) if strangers else Ok({name: numpy.array([[lanes]], numpy.float32) for name, lanes in uniform.items()})

            uniform = (
                catch(msgspec.json.Decoder(dict[str, tuple[float, ...]]).decode, exception=msgspec.DecodeError)(file.parts[0].get_string_attribute(_UNIFORM, "{}"))
                .map_error(lambda error: Fault.of(Reason.INVALID, path, error, member=_UNIFORM))
                .bind(stated)
            )
            planes = file.display_planes(tuple((layer.part, layer.qualified(lane)) for lane in _lanes(schema.channels[name])) for name, layer in layers)
            metadata = {name: value for name, value in file.metadata().items() if name.startswith("material:") and name not in {_UNIFORM, _PROPERTIES} and isinstance(value, str)}
            return combined(
                lambda whole, read: cls.of(schema, chain(whole.items(), zip((name for name, _ in layers), read, strict=True)), metadata=metadata),
                uniform,
                planes,
            )

        def schema(file: Multilayer, /) -> Outcome[Listing]:
            if listing is not None:
                return Ok(listing)
            stated = file.parts[0].get_string_attribute(_PROPERTIES)
            if not stated:
                return packaged_listing()
            return (
                catch(msgspec.json.Decoder(tuple[Channel, ...]).decode, exception=msgspec.DecodeError)(stated)
                .map_error(lambda error: Fault.of(Reason.INVALID, path, error, member=_PROPERTIES))
                .map(lambda channels: Listing(formations=(), components=(), properties=channels))
            )

        return Multilayer.read(path).bind(lambda file: schema(file).bind(lambda held: decoded(file, held)))

    @property
    def _planes(self) -> Mapping[str, Plane]:
        redundant = {name for name, (parent, _) in self.listing.subchannels.items() if parent in self.values}
        return {name: plane for name, plane in self.values.items() if name not in redundant}

    def attributes(self, layers: Container[str] = (), /, *, metadata: Mapping[str, str] = MappingProxyType({})) -> dict[str, str]:
        """Physical metadata and the constant stored properties omitted from image layers."""
        uniform = {
            name: plane[0, 0].tolist()
            for name, plane in self._planes.items()
            if name not in layers and plane.shape[:2] == (1, 1) and not self.listing.channels[name].derived
        }
        return {**self.metadata, **metadata, _UNIFORM: msgspec.json.encode(uniform).decode()}

    def written(self, path: Path, /, *, metadata: Mapping[str, str] = MappingProxyType({})) -> Outcome[Path]:
        """Publishes one lossless part per varying or derived property, with uniform stored lanes in the texel header."""
        planes = self._planes
        layers = {name: plane for name, plane in planes.items() if plane.shape[:2] != (1, 1) or self.listing.channels[name].derived}
        published = layers or dict(islice(planes.items(), 1))
        if not published:
            return Error(Fault.of(Reason.ABSENT, path, member="material layers"))
        rows, columns = self.extent
        parts = tuple((Pass(layer=name, channels=_lanes(self.listing.channels[name]), role=PassRole.DATA),) for name in published)
        return Multilayer.written(
            path,
            parts,
            Storage(),
            (columns, rows),
            self.attributes(published, metadata=metadata),
            lambda part: Ok(numpy.broadcast_to(published[part.layer], (rows, columns, len(part.channels)))),
            part_fields={parts[0]: {_PROPERTIES: msgspec.json.encode(self.listing.properties).decode()}},
        )

    def extended(self, texels: float = math.inf, /, *, periodic: tuple[bool, bool] = (False, False)) -> Self:
        """Extends covered texels by distance, with optional row and column wrapping, leaving coverage as baked."""
        covered = self[COVERAGE][..., 0] > 0.0
        if texels <= 0 or covered.all() or not covered.any():
            return self
        padding = tuple(math.ceil(min(size // 2, texels)) * wrap for size, wrap in zip(covered.shape, periodic, strict=True))
        window = tuple(slice(pad, pad + size) for pad, size in zip(padding, covered.shape, strict=True))
        gaps = numpy.pad(~covered, tuple((pad, pad) for pad in padding), mode="wrap") if any(padding) else ~covered
        if math.isfinite(texels):
            distances, nearest = distance_transform_edt(gaps, return_indices=True)
        else:
            distances, nearest = None, distance_transform_edt(gaps, return_distances=False, return_indices=True)
        samples = tuple((indices[window] - pad) % size if pad else indices[window] for indices, pad, size in zip(nearest, padding, covered.shape, strict=True))
        if distances is not None:
            within = distances[window] <= texels
            own = numpy.indices(covered.shape, dtype=nearest.dtype, sparse=True)
            samples = tuple(numpy.where(within, source, original) for source, original in zip(samples, own, strict=True))
        return msgspec.structs.replace(self, values={**self.values, **{name: values[samples] for name, values in self.varying.items() if name != COVERAGE}})


# --- [OPERATIONS] -----------------------------------------------------------------------


def _lanes(channel: Channel, /) -> tuple[str, ...]:
    return tuple(("RGBA" if channel.color else "XYZW")[: channel.lanes])


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["COVERAGE", "PITCH", "MaterialMaps"]
