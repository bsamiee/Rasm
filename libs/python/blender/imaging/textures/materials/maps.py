"""Baked surface properties over a raster, restated as OpenPBR inputs and exchanged as OpenEXR."""

from collections import Counter
from collections.abc import Container, Iterable, Mapping
from functools import partial
from itertools import chain, islice
import math
from pathlib import Path
from types import MappingProxyType
from typing import Final, Self

from expression import Error, Ok
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
from scipy.ndimage import distance_transform_edt

from rasm.rasters.files.formats import Deflate, Storage
from rasm.rasters.files.images import opened
from rasm.rasters.files.multilayer import Layer, Multilayer, Pass, PassRole
from rasm.records.faults import combined, completed, Fault, Outcome, Reason
from rasm.records.files import atomic_write
from rasm.textures.materials.listing import Channel, Listing, packaged_listing, Plane

# --- [VALUES] ---------------------------------------------------------------------------

COVERAGE: Final = "coverage"
_PITCH: Final = "material:texel-meters"
_CHART: Final = "material:uv_map"
_EDGE: Final = "material:edge-meters"
_UNIFORM: Final = "material:texel"
_PROPERTIES: Final = "material:properties"
_WIRED: Final = frozenset({"conductor", "edge_tint", "scattering", "dispersion", "conductor_weight", "anisotropy", "coat_anisotropy", "coat_thickness"})
_RELIEF: Final = frozenset({"height", "coat_height", "slope", "coat_slope", "slope_variance", "coat_slope_variance", "slope_covariance", "coat_slope_covariance", COVERAGE})

# --- [TYPES] ----------------------------------------------------------------------------


class Window(msgspec.Struct, frozen=True):
    """Rectangle of texels counted from the top left of a raster."""

    left: int
    top: int
    width: int
    height: int

    @classmethod
    def cut(cls, shape: tuple[int, int], side: tuple[int, int], /) -> tuple[Self, ...]:
        """Cuts a raster of `shape` rows and columns into windows of at most `side`, from the top row by row."""
        rows, columns = shape
        return tuple(cls(left, top, min(side[1], columns - left), min(side[0], rows - top)) for top in range(0, rows, side[0]) for left in range(0, columns, side[1]))


class OpenPBR(msgspec.Struct, frozen=True, eq=False):
    """A bake as the inputs OpenPBR 1.1 names, in SI units and linear Rec.709.

    - `terms`: `(rows, columns, lanes)` by input name, `(1, 1, lanes)` where one value holds everywhere. Lobes of zero weight are left out
    - `axes`: Stretch of the `specular`, `coat` and `haze` highlights as a vector at twice its angle, x right and y up, its length the anisotropy
    - `haze`: Color of a second highlight, the share of that color it takes from the first, and its roughness, which OpenPBR has no input for
    - `omitted`: Properties the bake holds that no term carries
    """

    terms: Mapping[str, Plane]
    axes: Mapping[str, Plane]
    haze: Plane
    omitted: tuple[str, ...]


class MaterialMaps(msgspec.Struct, frozen=True, eq=False):
    """Top-first `(rows, columns, lanes)` values by the exchange name of a listed property, `(1, 1, lanes)` where one value holds everywhere.

    - `pitch`: Meters between texels
    - `uv_map`: UV layer the texels follow, `None` for a tile that repeats
    - `edge`: Longest mesh edge in meters the relief needs to show in the outline, `None` to leave relief to shading
    - `limits`: Least and most of each lane by property, `(2, lanes)`, over the surface these texels are a window of
    """

    listing: Listing
    values: Mapping[str, Plane]
    shape: tuple[int, int] | None = None
    metadata: Mapping[str, str] = MappingProxyType({})
    pitch: float | None = None
    uv_map: str | None = None
    edge: float | None = None
    limits: Mapping[str, Plane] = MappingProxyType({})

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

    def reach(self, name: str, /) -> Plane:
        """Least and most of each lane of a property over the whole surface."""
        match self.limits.get(name), self.listing.subchannels.get(name):
            case None, (parent, lanes) if parent in self.limits:
                return self.limits[parent][:, lanes]
            case None, _:
                plane = self[name]
                return numpy.stack((plane.min(axis=(0, 1)), plane.max(axis=(0, 1))))
            case stated, _:
                return stated

    @property
    def varying(self) -> Mapping[str, Plane]:
        """Properties that differ between texels."""
        return {name: values for name, values in self.values.items() if values.shape[:2] != (1, 1)}

    @property
    def outermost(self) -> Plane:
        """Height in meters of the outermost surface, the substance's own where the bake states no coat height."""
        return self["height" if self.sampled("coat_height") is None else "coat_height"]

    @property
    def laid(self) -> Plane:
        """Depth in meters of the coat that lies on the substance, its reference depth where neither height tells."""
        return numpy.where(self.outermost > self["height"], self.outermost - self["height"], self["coat_thickness"])

    @classmethod
    def of(
        cls,
        listing: Listing,
        values: Iterable[tuple[str, Plane]],
        /,
        *,
        metadata: Mapping[str, str] = MappingProxyType({}),
        pitch: float | None = None,
        uv_map: str | None = None,
        limits: Mapping[str, Plane] = MappingProxyType({}),
    ) -> Self:
        """Takes planes one after the other and keeps one texel of every property that is the same everywhere."""
        held = {name: (plane.shape[:2], plane if numpy.ptp(plane, axis=(0, 1)).any() else plane[:1, :1].copy()) for name, plane in values}
        rows, columns = numpy.broadcast_shapes((1, 1), *(extent for extent, _ in held.values()))
        return cls(listing, {name: plane for name, (_, plane) in held.items()}, (rows, columns), metadata, pitch, uv_map, limits=limits)

    @classmethod
    def composed(cls, parts: Iterable[tuple[NDArray[numpy.bool_], Self]], /) -> Self:
        """Takes each texel from the part whose mask holds it, over parts of one listing and raster. The first part gives the texels no mask holds."""
        masks, held = zip(*parts, strict=True)
        first: Self = held[0]
        rows, columns = first.extent

        def laid(name: str, /) -> Plane:
            planes = tuple(part[name] for part in held)
            whole = numpy.broadcast_to(planes[0], (rows, columns, planes[0].shape[-1])).copy()
            for mask, plane in zip(masks, planes, strict=True):
                numpy.copyto(whole, plane, where=mask[..., None])
            return whole

        names = dict.fromkeys(chain.from_iterable(part.values for part in held))
        return msgspec.structs.replace(
            first, values=cls.of(first.listing, ((name, laid(name)) for name in names if not first.listing.channels[name].derived or all(name in part.values for part in held))).values
        )

    def window(self, window: Window, /) -> Self:
        """Cuts every varying property to one window, keeping the limits of the whole."""
        columns, rows = slice(window.left, window.left + window.width), slice(window.top, window.top + window.height)
        limits = {name: self.reach(name) for name in self.values}
        return msgspec.structs.replace(self, values={**self.values, **{name: plane[rows, columns] for name, plane in self.varying.items()}}, shape=(window.height, window.width), limits=limits)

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

    def openpbr(self, *, white_luminance: float = 1.0) -> OpenPBR:
        """Restates the bake as OpenPBR 1.1, with emission of `white_luminance` cd/m² as 1.0.

        Metal and body share the base and specular inputs by metalness. The medium takes a scattering
        coefficient over a depth that keeps its extinction and every coefficient at most 1. A window
        scales by the limits of the whole surface, so windows of one bake meet.

        Returns:
            Terms, highlight axes and the names of what no term carries.
        """
        tiny = numpy.finfo(numpy.float32).tiny
        stored = tuple(channel for channel in self.listing.properties if not channel.derived)
        fed = {term: (channel.exchange, lanes) for channel in stored for term, lanes in zip(channel.inputs, (slice(3), slice(3, None)), strict=False)}
        given = {term: self[name][..., lanes] for term, (name, lanes) in fed.items()}
        conductor, scattering, rough, moment = (self[name] for name in ("conductor", "scattering", "specular_roughness", "anisotropy"))
        metalness = numpy.maximum(conductor[..., 3:], given["base_metalness"])

        def joined(body: Plane, metal: Plane, /) -> Plane:
            return body + metalness * (metal - body)

        def highlight(roughness: Plane, slopes: Plane, /) -> tuple[Plane, Plane]:
            steep = slopes / numpy.maximum(1.0, numpy.linalg.norm(slopes, axis=-1, keepdims=True) / (1.0 - 2.0**-12))
            strength = numpy.linalg.norm(steep, axis=-1, keepdims=True)
            narrowed = numpy.sqrt(1.0 - strength**2)
            return roughness * narrowed**0.25, steep * numpy.array((2.0, -2.0), numpy.float32) / (1.0 + strength + narrowed)

        specular, along = highlight(rough, moment)
        coat, across = highlight(given["coat_roughness"], self["coat_anisotropy"])
        wide, crossed = highlight(self["haze_roughness"], self["haze_anisotropy"])

        optical, densest = (-numpy.log(numpy.clip(color[..., :3], tiny, 1.0)) for color in (self["transmission_color"], self.reach("transmission_color")[0]))
        clearing = 1.0 / max(1.0, float((self.reach("scattering")[1, :3] * densest).max()), float(densest.max()) / -math.log(1e-5))
        span = numpy.where(given["transmission_depth"] > 0.0, numpy.float32(clearing), numpy.float32(1.0))
        farthest = self.reach("subsurface_radius_scale")[1, :3].max(keepdims=True).reshape(1, 1, 1)
        reference, one = self["coat_thickness"], numpy.ones((1, 1, 1), numpy.float32)
        terms = given | {
            "base_color": joined(given["base_color"] * given["base_weight"], conductor[..., :3]),
            "base_weight": one,
            "base_metalness": metalness,
            "specular_color": joined(given["specular_color"], self["edge_tint"]),
            "specular_weight": joined(given["specular_weight"], self["conductor_weight"]),
            "specular_roughness": specular,
            "transmission_color": numpy.exp(-span * optical),
            "transmission_depth": span * given["transmission_depth"],
            "transmission_scatter": span * scattering * optical,
            "transmission_dispersion_scale": self["dispersion"],
            "transmission_dispersion_abbe_number": one,
            "subsurface_radius": farthest,
            "subsurface_radius_scale": given["subsurface_radius_scale"] / numpy.maximum(farthest, tiny),
            "coat_color": given["coat_color"] ** numpy.where(reference > 0.0, self.laid / numpy.maximum(reference, tiny), 1.0),
            "coat_roughness": coat,
            "emission_luminance": given["emission_luminance"] / white_luminance,
        }
        idle = tuple(
            term.removesuffix(measure)
            for term, (name, lanes) in fed.items()
            for measure in ("weight", "luminance")
            if term.endswith(measure) and term not in {"base_weight", "specular_weight"} and not self.reach(name)[1, lanes].any()
        )
        carried = _WIRED | _RELIEF | {name for name, _ in fed.values()}
        unused = tuple(name for name in ("haze", "fluorescence") if not self.reach(name)[1, 3:].any())
        return OpenPBR(
            terms={term: plane for term, plane in terms.items() if not term.startswith(idle)},
            axes={"specular": along, "coat": across, "haze": crossed},
            haze=numpy.dstack([numpy.broadcast_to(plane, (*numpy.broadcast_shapes(self["haze"].shape[:2], wide.shape[:2]), plane.shape[-1])) for plane in (self["haze"], wide)]),
            omitted=tuple(
                name
                for name in self.listing.stored
                if name not in carried and not name.startswith(unused) and (self.reach(name) != numpy.array(self.listing.channels[name].unformed, numpy.float32)).any()
            ),
        )

    # --- [FILES]

    @classmethod
    def read(cls, path: Path, listing: Listing | None = None, /, *, window: Window | None = None) -> Outcome[Self]:
        """Reads varying and uniform properties, whole or in one window. Self-describing bakes reopen without the shader library."""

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

            def built(whole: dict[str, Plane], read: tuple[Plane, ...], /) -> Self:
                pitch, edge = (float(text) if (text := texts.get(name)) else None for name in (_PITCH, _EDGE))
                planes = chain(whole.items(), zip((name for name, _ in layers), read, strict=True))
                return msgspec.structs.replace(cls.of(schema, planes, metadata=metadata, pitch=pitch, uv_map=texts.get(_CHART) or None), edge=edge)

            uniform = (
                catch(msgspec.json.Decoder(dict[str, tuple[float, ...]]).decode, exception=msgspec.DecodeError)(file.parts[0].get_string_attribute(_UNIFORM, "{}"))
                .map_error(lambda error: Fault.of(Reason.INVALID, path, error, member=_UNIFORM))
                .bind(stated)
            )
            picks = tuple(tuple((layer.part, layer.qualified(lane)) for lane in _lanes(schema.channels[name])) for name, layer in layers)
            texts = {name: value for name, value in file.metadata().items() if name.startswith("material:") and isinstance(value, str)}
            metadata = {name: value for name, value in texts.items() if name not in {_PITCH, _CHART, _EDGE, _UNIFORM, _PROPERTIES}}
            return combined(uniform, file.display_planes(picks) if window is None else _windowed(file, picks, window)).map(built)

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

        return Multilayer.read(path).bind(lambda file: schema(file).bind(partial(decoded, file)))

    @property
    def _planes(self) -> Mapping[str, Plane]:
        redundant = {name for name, (parent, _) in self.listing.subchannels.items() if parent in self.values}
        return {name: plane for name, plane in self.values.items() if name not in redundant}

    def attributes(self, layers: Container[str] = (), /, *, metadata: Mapping[str, str] = MappingProxyType({})) -> dict[str, str]:
        """Physical metadata and the constant stored properties omitted from image layers."""
        uniform = {name: plane[0, 0].tolist() for name, plane in self._planes.items() if name not in layers and plane.shape[:2] == (1, 1) and not self.listing.channels[name].derived}
        placed = {_PITCH: "" if self.pitch is None else str(self.pitch), _CHART: self.uv_map or "", _EDGE: "" if self.edge is None else str(self.edge)}
        return {**self.metadata, **metadata, **{name: text for name, text in placed.items() if text}, _UNIFORM: msgspec.json.encode(uniform).decode()}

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

    @classmethod
    def stream(cls, path: Path, shape: tuple[int, int], bands: Iterable[Outcome[Self]], /, *, metadata: Mapping[str, str] = MappingProxyType({})) -> Outcome[Path]:
        """Writes a surface of `shape` rows and columns from full-width bands that follow each other down it, one band in memory at a time.

        The first band names the properties of the file, and every band holds them.

        Returns:
            Path, or the fault of the first band that failed or did not fit, with no file left behind.
        """

        def encoded(stage: Path, output: OpenImageIO.ImageOutput, /) -> Outcome[object]:
            def answered(*, done: bool) -> Outcome[None]:
                return Ok(None) if done else Error(Fault.of(Reason.UNWRITABLE, path, output.geterror()))

            def started(band: Self, /) -> Outcome[None]:
                channels = [f"{name}.{lane}" for name in band._planes for lane in _lanes(band.listing.channels[name])]
                spec = OpenImageIO.ImageSpec(shape[1], shape[0], len(channels), OpenImageIO.FLOAT)
                spec.channelnames = tuple(channels)
                listed = {_PROPERTIES: msgspec.json.encode(band.listing.properties).decode()}
                for name, text in {**band.attributes(band._planes, metadata=metadata), **listed}.items():
                    spec.attribute(name, text)
                for name, kind, value in Deflate().attributes:
                    spec.attribute(name, kind, value)
                return answered(done=output.open(str(stage), spec))

            def appended(top: int, names: tuple[str, ...], band: Self, /) -> Outcome[int]:
                rows, columns = band.extent
                missing = tuple(name for name in names if band.sampled(name) is None)
                if missing or columns != shape[1] or top + rows > shape[0]:
                    return Error(Fault.of(Reason.OUTSIDE, path, missing or band.extent, member=f"bands of {shape[1]} columns holding every property"))
                pixels = numpy.concatenate(tuple(numpy.broadcast_to(band[name], (rows, columns, band.listing.channels[name].lanes)) for name in names), axis=-1, dtype=numpy.float32)
                return answered(done=output.write_scanlines(top, top + rows, 0, pixels)).map(lambda _: top + rows)

            def rows(first: Self, following: Iterable[Outcome[Self]], /) -> Outcome[int]:
                names = tuple(first._planes)
                state: Outcome[int] = started(first).bind(lambda _: appended(0, names, first))
                for band in following:
                    state = combined(state, band).bind(lambda top, held: appended(top, names, held))
                    if state.is_error():
                        break
                return state.filter_with(lambda bottom: bottom == shape[0], lambda bottom: Fault.of(Reason.UNMET, path, f"{bottom} rows", member=f"{shape[0]} rows"))

            source = iter(bands)
            first = next(source, None)
            try:
                written = Error(Fault.of(Reason.ABSENT, path, member="material bands")) if first is None else first.bind(lambda band: rows(band, source))
            finally:
                closed = output.close()
            return written.bind(lambda _: answered(done=closed))

        output = OpenImageIO.ImageOutput.create("openexr")
        return Error(Fault.of(Reason.UNWRITABLE, path, OpenImageIO.geterror())) if output is None else atomic_write(path, lambda stage: encoded(stage, output))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _lanes(channel: Channel, /) -> tuple[str, ...]:
    return tuple(("RGBA" if channel.color else "XYZW")[: channel.lanes])


def _windowed(file: Multilayer, picks: tuple[tuple[tuple[int, str], ...], ...], window: Window, /) -> Outcome[tuple[Plane, ...]]:
    """Reads the rows a window crosses and cuts its columns, one property after the other."""
    bottom = window.top + window.height

    def plane(image: OpenImageIO.ImageInput, pick: tuple[tuple[int, str], ...], /) -> Outcome[Plane]:
        part = pick[0][0]
        spec = file.parts[part]
        lanes = tuple(spec.channelindex(name) for _, name in pick)
        first, last = min(lanes), max(lanes) + 1
        if (spec.x, spec.y, spec.width, spec.height) != (spec.full_x, spec.full_y, spec.full_width, spec.full_height) or first < 0 or bottom > spec.height or window.left + window.width > spec.width:
            return Error(Fault.of(Reason.OUTSIDE, file.path, window, member=f"windows of {spec.width} by {spec.height} texels"))
        rows = image.read_scanlines(part, 0, spec.y + window.top, spec.y + bottom, 0, first, last, OpenImageIO.FLOAT)
        if rows is None:
            return Error(Fault.of(Reason.UNREADABLE, file.path, image.geterror()))
        columns = numpy.asarray(rows, numpy.float32).reshape(window.height, spec.width, last - first)[:, window.left : window.left + window.width]
        return Ok(numpy.ascontiguousarray(columns[..., [lane - first for lane in lanes]]))

    return opened(file.path, lambda image: completed(plane(image, pick) for pick in picks))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["COVERAGE", "MaterialMaps", "OpenPBR", "Window"]
