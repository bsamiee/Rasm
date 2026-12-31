"""Texture files of a surface, packed as another program reads them."""

from collections.abc import Container, Generator, Iterable, Mapping
from contextlib import ExitStack
from functools import cached_property, partial
from itertools import compress
import math
from pathlib import Path
from typing import Final

from expression import Error, Ok
from MaterialX.PyMaterialXCore import Document
from MaterialX.PyMaterialXFormat import writeToXmlString
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.rasters.color.processors import space_processor
from rasm.rasters.files.buffers import applied, Depth
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import BandFile
from rasm.records.faults import combined, completed, Fault, Outcome, Reason
from rasm.records.files import atomic_write
from rasm.records.iterables import grouped
from rasm.records.progress import portion
from rasm.textures.errors import TextureReason
from rasm.textures.materials.library import MaterialLibrary, packaged_library
from rasm.textures.materials.listing import DeliveryRules, listed, Listing, Plane, Transform
from rasm.textures.materials.maps import beside, COVERAGE, in_bands, MaterialFile, MaterialMaps, OpenPBR, SLOPES, Window
from rasm.textures.materials.texture_sets import BRIGHTNESS, color_config, inverted, Lane, LAYOUT, Levels, recovered, selected, TextureFile
from rasm.textures.materialx.surfaces import Direction, surface_document, SurfaceLane, Texture

# --- [VALUES] ---------------------------------------------------------------------------

_INCH: Final = 0.0254

_LAYERS: Final = ("coat_color", "subsurface_color", "transmission_color", "fluorescence")
"""Layers a set can lack a picture for, by the property whose fourth lane weighs them, in the order a fold takes their factors."""

_BODY: Final = frozenset({"base_color", "slope", "specular_roughness"})
"""What a fold changes. A property that follows from one of these first shows the light of the layers taken in."""

# --- [TYPES] ----------------------------------------------------------------------------

type _Spans = tuple[Mapping[str, NDArray[numpy.float64]], ...]
"""Measures of each lane by name, as `_measured` takes them, of the OpenPBR inputs, of all beside them, of what the files hold and of what comes back changed."""


class _Sheet(msgspec.Struct, frozen=True, eq=False):
    """A texture that takes its rows from the top down, each channel a lane of the surface between levels of its own, a color coded for a display."""

    file: TextureFile
    lanes: tuple[Lane, ...]
    levels: tuple[Levels, ...]
    encode: PyOpenColorIO.CPUProcessor | None
    output: BandFile

    def step(self, position: int, /) -> float:
        """How far apart two values lie that a channel tells apart."""
        return abs(self.levels[position].white - self.levels[position].black) / ((1 << self.output.storage.depth.bits) - 1)

    def held(self, position: int, planes: Mapping[str, Plane], /) -> Plane:
        """What a channel gives back, values past either of its ends at that end."""
        lane, ends = self.lanes[position], self.levels[position]
        return numpy.clip(planes[lane.name][..., lane.index], min(ends.black, ends.white), max(ends.black, ends.white))

    def write(self, planes: Mapping[str, Plane], window: Window, /) -> Outcome[None]:
        """Packs and writes the rows of a window."""
        coded = (levels.coded(planes[lane.name][..., lane.index : lane.index + 1]) for lane, levels in zip(self.lanes, self.levels, strict=True))
        pixels = beside(*coded, shape=window.shape())
        return self.output.write(window.top, pixels if self.encode is None else applied(self.encode, pixels, straight=True))


class _Packing(msgspec.Struct, frozen=True, eq=False, dict=True):
    """How files share out a surface, by the limits of its properties over the covered texels.

    - `best`: File and channel a reader takes each component from
    - `outer`: Property a channel holds in place of the one it names
    """

    whole: MaterialMaps
    properties: tuple[str, ...]
    best: Mapping[Lane, tuple[int, int]]
    outer: Mapping[str, str]

    @cached_property
    def white(self) -> float | None:
        """Luminance of a white texel, where files hold the color of the light and not how bright it is."""
        glows = any(Lane("emission_color", index) in self.best for index in range(3)) and Lane("emission_color", 3) not in self.best
        return float(self.whole.reach("emission_color")[1, 3]) if glows else None

    @cached_property
    def sunk(self) -> tuple[str, ...]:
        """Layers without a file, whose light the shared color, highlight and slope take in."""
        colored = any(Lane("color", index) in self.best for index in range(3))
        return tuple(name for name in _LAYERS if colored and name not in self.properties and self.whole.reach(name)[1, 3] > 0.0)

    @property
    def joins(self) -> bool:
        """Whether one highlight stands for the core and the haze."""
        return any(name.startswith("joined_") for name in self.properties)

    @cached_property
    def shown(self) -> frozenset[str]:
        """What files hold as the surface looks with those layers taken in and its light beside white."""
        return frozenset({"emission_color", *(name for name, sources in self.whole.listing.sources.items() if sources[0] in _BODY)})

    @property
    def supplied(self) -> set[str]:
        """Properties and lanes no constant states: what files hold or give back, what went into them, and what has no meaning without its own."""
        listing, zero = self.whole.listing, numpy.zeros((1, 1), numpy.float32)
        layers = {name: listing.layers[name][0] for name in (*self.whole.limits, *self.whole.values)}
        gone = {name for name, layer in layers.items() if name in self.outer or layer in self.sunk or (self.joins and layer == "haze" and name not in self.properties)}

        def told(name: str, /) -> bool:
            """Whether files or constants tell every lane of a property."""
            ends = enumerate(self.whole.reach(name).T.tolist())
            return all(Lane(name, index).address(listing) in self.best or (least == most and name not in gone) for index, (least, most) in ends)

        lanes = grouped((lane.name, (lane.index, zero)) for lane in self.best if lane.name in listing.sources)
        mixed = (name for name in lanes if (self.sunk and name in self.shown) or not all(told(source) for source in listing.sources[name] if self.matters(source)))
        back = (lane for name in mixed for lane in inverted(name, dict(lanes[name]), lambda *_: zero, listing))
        light = () if self.white is None else (Lane("emission_color", 3),)
        return gone.union(map(str, (*self.best, *back, *light)))

    def matters(self, name: str, /) -> bool:
        """Whether a property shows anywhere: one of a layer where the layer does, and one it can lack once it differs from an untouched surface."""
        listing = self.whole.listing
        layer, index, always = listing.layers[name]
        differs = (self.whole.reach(name) != numpy.array(listing.channels[name].unformed, numpy.float32)).any()
        return (index is None or self.whole.reach(layer)[1, index] > 0.0) and bool(always or differs)

    def credit(self, name: str, known: Container[Lane], steps: Mapping[Lane, float], /) -> tuple[bool, float | None]:
        """Whether a channel or a constant tells anything of a property, and how near it has to come back, `None` where constants tell it whole or nothing does."""
        listing = self.whole.listing

        def carries(lane: Lane, /) -> bool:
            """Whether a channel shows part of the property, the fourth of a shared color only how clear it is."""
            if lane.name == "color" and (lane.index == 3) != (name == "geometry_opacity"):
                return False
            own = lane.name == Lane(name).address(listing).name or name == self.outer.get(lane.name)
            return own or name in listing.sources.get(lane.name, ()) or (lane.name in self.shown and listing.layers[name][0] in self.sunk)

        lanes = tuple(Lane(name, index).address(listing) in known for index in range(listing.channels[name].lanes))
        near = tuple(steps[lane] for lane in filter(carries, self.best))
        held = bool(near) or any(lanes)
        return held, max(near, default=0.0) if held and not all(lanes) else None

    def delivered(self, maps: MaterialMaps, library: MaterialLibrary | None, /) -> MaterialMaps:
        """States the light of a surface beside that of a white texel where files hold its color alone, and takes the layers without a file into its color, highlight and slope and off it."""
        listing, light, zero = maps.listing, maps["emission_color"], numpy.zeros((1, 1, 1), numpy.float32)
        values = {**maps.values, **({} if self.white is None else {"emission_color": beside(light[..., :3] * light[..., 3:] / (self.white or 1.0), zero + numpy.float32(self.white))})}
        if library is None:
            return msgspec.structs.replace(maps, values=values)
        given = {name: plane for name, plane in values.items() if name not in listing.sources} | {name: maps[name] for name in SLOPES.values()}
        coat, subsurface, transmission, fluorescence = (float(name in self.sunk) for name in _LAYERS)
        folded = library.folded(given, (coat, subsurface, transmission, fluorescence), {source for sources in listing.sources.values() for source in sources}, joined=self.joins)
        held = folded | {name: beside(maps[name][..., :3], zero) for name in self.sunk}
        return msgspec.structs.replace(maps, values=given | held, limits={name: reach for name, reach in maps.limits.items() if name not in held})

    def document(self, spans: _Spans, sheets: tuple[_Sheet, ...], stem: str, gone: Container[str | None], /) -> tuple[Document, tuple[Fault, ...]]:
        """Shades the packed files with OpenPBR, by what its inputs and all beside them are over the covered texels, and lists the inputs it states only approximately beyond what is `gone` from the files."""
        whole, listing, losses, (inputs, around, filed, _) = self.whole, self.whole.listing, list[Fault](), spans
        farthest = float(inputs["subsurface_radius"][1, 0]) or 1.0 if "subsurface_radius" in inputs else 1.0

        def lost(property_name: str, term: str, cause: str, /) -> None:
            losses.extend(() if property_name in gone else Fault.of(TextureReason.APPROXIMATED, stem, cause, member=term))

        def metric(name: str, /) -> float:
            """Meters in one unit of a property the listing states in micrometers."""
            return 1e-6 if listing.channels[name].code == "um" else 1.0

        held, reached = dict[Lane, SurfaceLane](), dict[SurfaceLane, NDArray[numpy.float64]]()
        for component, (number, position) in self.best.items():
            sheet, lane = sheets[number], sheets[number].lanes[position]
            scale = 1.0 / farthest if lane.name == "subsurface_radius_scale" else metric(lane.name)
            texture, ends = Texture(sheet.output.path.name, len(sheet.lanes), sheet.file.color), sheet.levels[position]
            held[component] = SurfaceLane(texture, position, ends.black * scale, ends.white * scale)
            reached[held[component]] = filed[lane.name][:2, lane.index] * scale
        packed = held | {Lane(*lane.stored).address(listing): channel for lane, channel in held.items() if lane.name in listing.sources}
        fed = {term: (channel.exchange, 3 * index) for channel in listing.properties for index, term in enumerate(channel.inputs)}

        def carried(term: str, /) -> tuple[float | SurfaceLane, ...]:
            """Finds the channel of each lane of an input that varies, or states the one value left of it."""
            (name, offset), ends = fed.get(term, (term, 0)), inputs[term] * (metric(fed[term][0]) if term in fed else 1.0)
            found, varies = tuple(packed.get(Lane(name, offset + index).address(listing)) for index in range(ends.shape[1])), ends[1] - ends[0] > numpy.finfo(numpy.float32).eps
            if None in compress(found, varies):
                lost(name, term, "The document states one value for the whole surface")
            elif varies.any() and not all(channel is None or numpy.allclose(reached[channel], span, rtol=1e-3) for channel, span in zip(found, ends[:2].T, strict=True)):
                lost(name, term, "Its file holds one property alone, and this input takes in others")
            return tuple(value if channel is None or not varies.any() else channel for value, channel in zip(ends[2].tolist(), found, strict=True))

        def stretched(layer: str, /) -> dict[str, tuple[float, ...]]:
            """States the direction of a brushed or turned highlight as one tangent."""
            lobe = layer.removesuffix("_") or "specular"
            (least, most, (x, y)), term = around[lobe], f"{lobe}_roughness_anisotropy"
            strength, angle = math.hypot(x, y), 0.5 * math.atan2(y, x)
            if (least != most).any():
                lost(f"{layer}anisotropy", term, "The document states one direction for the whole surface")
            return {term: (strength,), f"geometry_{layer}tangent": (math.cos(angle), math.sin(angle), 0.0)} if strength > 0.0 else {}

        def facing(term: str, /) -> tuple[float | SurfaceLane, ...] | Direction | None:
            """Finds the channels of a direction or of its slopes, and the covered mean of a slope none of them tells."""
            slope, (right, up, outward) = SLOPES[term], (held.get(Lane(term, index)) for index in range(3))
            (least, most, mean), rises = around[slope], tuple(held.get(Lane(slope, index)) for index in range(2))
            missing = tuple(rise is None and (side is None or (outward is None and None in {right, up})) for rise, side in zip(rises, (right, up), strict=True))
            if all(missing):
                length = math.hypot(*mean, 1.0)
                return (float(-mean[0]) / length, float(mean[1]) / length, 1.0 / length) if mean.any() and (least == most).all() else None
            if right is not None and up is not None and outward is not None and rises == (None, None):
                return right, up, outward
            across, down = (value if lacks else rise for rise, lacks, value in zip(rises, missing, mean.tolist(), strict=True))
            return Direction((right, up, outward), (across, down))

        def beyond(name: str, plain: float, /) -> float | SurfaceLane | None:
            """Finds the channel of what no input takes, or the value it has everywhere, `None` for a `plain` one."""
            least, most, _ = around[name][:, 0].tolist()
            return packed.get(Lane(name), least if least == most != plain else None)

        layers = ("", "coat_") if "coat_weight" in inputs else ("",)
        terms = {
            **{term: carried(term) for term in inputs},
            **{name: values for layer in layers for name, values in stretched(layer).items()},
            **{term: direction for term in (f"geometry_{layer}normal" for layer in layers) if (direction := facing(term)) is not None},
        }
        height, visibility = packed.get(Lane("coat_height")) or beyond("height", 0.0), beyond("visibility", 1.0)
        span = None if whole.pitch is None else (whole.pitch * whole.extent[1], whole.pitch * whole.extent[0])
        return surface_document(f"material_{stem}", terms, uv_map=whole.uv_map, size=span, height=height, visibility=visibility), tuple(losses)


class Delivery(msgspec.Struct, frozen=True):
    """Files written for another program, and what they could not carry."""

    paths: tuple[Path, ...]
    losses: tuple[Fault, ...] = ()


class TextureProfile(msgspec.Struct, frozen=True, dict=True):
    """Files a program expects of a surface, and what each channel of them holds."""

    files: tuple[TextureFile, ...]

    @classmethod
    def named(cls, listing: Listing | None = None, /) -> "dict[str, TextureProfile]":
        """Returns the profile of each program and exchange format the listing states, by its name."""

        def stated(held: Listing, /) -> "dict[str, TextureProfile]":
            return {name: cls(files) for name, files in msgspec.convert(held.profiles, dict[str, tuple[TextureFile, ...]]).items()}

        return listed(listing).map(stated).default_value({})

    @cached_property
    def properties(self) -> tuple[str, ...]:
        """What the channels of its files hold, in first-use order."""
        return tuple(dict.fromkeys(lane.name for file in self.files for lane in file.lanes))

    def sources(self, listing: Listing, /) -> tuple[str, ...]:
        """Stored properties the files and their document follow from, so one surface formed with those of several profiles serves them all."""
        packed = (Lane(source).address(listing).name for name in self.properties for source in listing.sources.get(name, (name,)))
        return tuple(dict.fromkeys((*OpenPBR.properties(listing), "visibility", *SLOPES.values(), *packed)))

    def write(self, surfaces: Mapping[str, MaterialMaps | MaterialFile], folder: Path, /, *, texels: int = 2**22) -> Generator[float, None, Outcome[Delivery]]:
        """Writes the textures of each surface by the name its files open with, about `texels` texels of it in memory at once, then the MaterialX document that shades with them on its tile or UV layer.

        Every file states its own layout, the range of each channel, where its texels lie and what is the
        same on all of them, so `TextureSet` reads the surface back, and it prints at its real size. Heights are
        those of the outermost surface, a coat included, unless a file of its own holds the coat. A coat, a
        translucency, a transmission or a fluorescence without a file goes into the shared color, highlight and
        slope. A property nobody stated is written at the value of an untouched surface. Closing the generator
        leaves every path of the surface it is at as it was.

        Returns:
            Files, and as losses each property that `TextureSet` reads back otherwise and each input the document states only approximately, properties nobody stated among them.
            Where a file cannot be written, its faults come first, then a `PUBLISHED` one for each file in place.

        Yields:
            Share done.
        """
        paths, losses = list[Path](), list[Fault]()
        for index, (stem, surface) in enumerate(surfaces.items()):
            written = yield from portion(self._packed(surface, folder / stem, paths, texels), start=index / len(surfaces), share=1.0 / len(surfaces))
            if isinstance(written, Error):
                return Error((written.error[0], *written.error[1:], *(fault for path in paths for fault in Fault.of(TextureReason.PUBLISHED, path))))
            losses.extend(written.ok)
        return Ok(Delivery(tuple(paths), tuple(losses)))

    def _packed(self, surface: MaterialMaps | MaterialFile, base: Path, paths: list[Path], texels: int, /) -> Generator[float, None, Outcome[tuple[Fault, ...]]]:
        """Writes one surface into files whose names open with `base`, puts each of them in place, added to `paths` as it is, and returns what they lose."""
        surveyed: Outcome[MaterialMaps | MaterialFile] = surface.surveyed(texels=texels) if isinstance(surface, MaterialFile) else Ok(surface.surveyed)
        prepared = combined(surveyed, space_processor(color_config(), "lin_rec709", "srgb_tx")).outcome
        if isinstance(prepared, Error):
            return prepared
        source, encode = prepared.ok
        whole = source.summary if isinstance(source, MaterialFile) else source
        if whole.reach(COVERAGE)[1, 0] <= 0.0:
            return Error(Fault.of(Reason.ABSENT, base.name, member="covered texels"))
        stated = frozenset(whole.values).union(source.layers if isinstance(source, MaterialFile) else ())
        listing, relief, far = whole.listing, ("height", "coat_height", COVERAGE), numpy.finfo(numpy.float32).max
        outer = {"height": "coat_height"} if "coat_height" in stated and "coat_height" not in self.properties else {}
        tilted = tuple(slope for name, slope in SLOPES.items() if not stated & {name, slope} and stated.intersection(relief[:2]))
        stated = stated.union(tilted)

        def fetch(names: Iterable[str], window: Window, /) -> Outcome[MaterialMaps]:
            return source.maps((*names, *relief), window=window) if isinstance(source, MaterialFile) else Ok(source.window(window))

        def read(names: Iterable[str], window: Window, /) -> Outcome[MaterialMaps]:
            """Reads properties over a window, and an extra row either side for slopes that heights alone tell, wrapping at periodic edges."""
            (rows, columns), wraps = whole.extent, whole.uv_map is None and whole.repeats[0]
            beyond = tuple(row for row in (window.top - 1, window.top + window.height) if wraps or 0 <= row < rows)

            def sloped(maps: MaterialMaps, edges: tuple[MaterialMaps, ...], /) -> MaterialMaps:
                above = window.top - 1 in beyond
                bands = (*edges[:above], maps, *edges[above:])
                heights = {name: numpy.concatenate([numpy.broadcast_to(band[name], (*band.extent, 1)) for band in bands]) for name in relief if name in stated}
                grown = msgspec.structs.replace(maps, values=heights, shape=None, repeats=(False, whole.repeats[1]))
                rises = {name: numpy.broadcast_to(grown[name], (*grown.extent, 2))[above : above + window.height] for name in tilted}
                return msgspec.structs.replace(maps, values={**maps.values, **rises})

            maps = fetch(names, window)
            return combined(maps, completed(fetch((), Window(0, row % rows, columns, 1)) for row in beyond)).map(sloped) if tilted else maps

        endless = (name for name in {outer.get(name, name) for name in self.properties} & whole.limits.keys() if (abs(whole.limits[name]) >= far).any())
        loose = (*tilted, *endless)

        def finite(maps: MaterialMaps, /) -> dict[str, NDArray[numpy.float64]]:
            """Measures covered texels without the largest number, which stands for none."""
            return {name: _measured(maps[name], (maps[COVERAGE] > 0.0) & (abs(maps[name]) < far)) for name in loose}

        fitted = completed(read(loose, window).map(finite) for window in (Window.bands(whole.extent, texels=texels) if loose else ()))
        if isinstance(fitted, Error):
            return fitted
        ends = _merged(fitted.ok)
        whole = msgspec.structs.replace(whole, limits={**whole.limits, **{name: numpy.asarray(ends[name][:2], numpy.float32) for name in tilted}})
        packing = _Packing(whole, self.properties, selected(dict(enumerate(self.files)), range(len(self.files)), listing), outer)
        density = {} if whole.pitch is None or whole.pitch <= 0.0 else {"XResolution": _INCH / whole.pitch, "YResolution": _INCH / whole.pitch, "ResolutionUnit": "in"}
        fields, constants = whole.header(packing.supplied)
        shared = fields if packing.white is None else {**fields, BRIGHTNESS: str(packing.white)}
        known = {Lane(name, index).address(listing): numpy.full((1, 1), value, numpy.float32) for name, lanes in constants.items() for index, value in lanes.items()}

        def sheet(file: TextureFile, /) -> Outcome[_Sheet]:
            """Starts a file. The second of two channels fills a third, as a picture of two has alpha."""
            filled = (*file.lanes, *file.lanes[1:]) if len(file.lanes) == 2 else file.lanes
            held = tuple(msgspec.structs.replace(lane, name=outer.get(lane.name, lane.name)) for lane in filled)
            reach = ((ends[lane.name] if lane.name in ends else whole.reach(lane.name))[:2, lane.index].tolist() for lane in held)
            ranges = tuple(lane.bounds(listing) or (Levels(*span) if all(map(math.isfinite, span)) else Levels(0.0, 0.0)) for lane, span in zip(held, reach, strict=True))
            spans = {lane.field: msgspec.json.encode(bounds).decode() for lane, bounds in zip(filled, ranges, strict=True)}
            texts, space = {**shared, **density, LAYOUT: msgspec.json.encode(file).decode(), **spans}, "srgb_tx" if file.color else PyOpenColorIO.ROLE_DATA
            path, names, storage = base.with_name(f"{base.name}_{file.suffix}.png"), tuple("RGBA"[: len(held)]) if len(held) > 1 else ("Y",), Storage(depth=Depth[file.depth.upper()])
            opened = BandFile.open(scope, path, whole.extent, names, texts, storage=storage, colorspace=space, config=color_config())
            return opened.map(lambda output: _Sheet(file, held, tuple(map(Lane.levels, held, ranges)), encode if file.color else None, output))

        with ExitStack() as scope:
            folding: Outcome[MaterialLibrary | None] = packaged_library() if packing.sunk else Ok(None)
            opened = combined(completed(map(sheet, self.files)), folding).outcome
            if isinstance(opened, Error):
                return opened
            (sheets, library), best = opened.ok, packing.best
            steps = {lane: sheets[number].step(position) for lane, (number, position) in best.items()}
            outcomes = {
                name: packing.credit(name, known, steps) for name in listing.distinct(tuple(filter(stated.__contains__, listing.channels))) if name not in listing.sources and packing.matters(name)
            }
            near = {name: step for name, (_, step) in outcomes.items() if step is not None}
            wanted = dict.fromkeys((*self.sources(listing), *self.properties, *near, *(listing.layers[name][0] for name in near)))
            readable = {lane: place for lane, place in best.items() if steps[lane] <= 1.0 or listing.channels[lane.name].transform is not Transform.IDENTITY}

            def banded(bands: tuple[_Spans, ...], window: Window, /) -> Generator[float, None, Outcome[tuple[_Spans, ...]]]:

                def written(maps: MaterialMaps, /) -> Outcome[tuple[_Spans, ...]]:
                    """Writes the light and what the body shows as files share them out, all else as it is, and finds what a reader gets back otherwise."""
                    shown = packing.delivered(maps, library)
                    planes = {name: (shown if name in packing.shown else maps)[name] for name in {lane.name for sheet in sheets for lane in sheet.lanes}}
                    samples = {lane: sheets[number].held(position, planes) for lane, (number, position) in readable.items()}
                    back = MaterialMaps(listing, recovered(samples, samples, known, packing.white or 0.0, listing))
                    spans = _spans(maps, shown.joined() if packing.joins else shown, planes, {name: _changed(name, maps, back, step) for name, step in near.items()})
                    return completed(sheet.write(planes, window) for sheet in sheets).map(lambda _: (*bands, spans))

                result = read(wanted, window).bind(written)
                yield 1.0
                return result

            bands = yield from portion(in_bands(whole.extent, Ok(tuple[_Spans, ...]()), banded, texels=texels if library is None else texels // 16), start=0.0, share=0.99)
            if isinstance(bands, Error):
                return bands
            _, around, _, changed = spans = tuple(_merged(parts) for parts in zip(*bands.ok, strict=True))
            conditions = {"", *compress(("covered", "mixed"), (around["beneath"][1].any(), around["mixed"][1].any()))}

            def loss(name: str, /) -> tuple[Fault, ...]:
                """Tells what the files of a set make of a property, by the rule its condition selects."""
                channel, rules = listing.channels[name], listing.deliveries.get("textures", DeliveryRules())
                held = outcomes[name][0] and not (name in outer and "covered" in conditions)
                lost = tuple(index for index in range(channel.lanes) if not held or (name in changed and changed[name][1, index] > 0.0))
                if not lost or (name == "coat_height" and "covered" not in conditions):
                    return ()
                rule = next(rule for rule in (*rules.properties.get(channel.name, ()), rules.otherwise) if rule.when in conditions)
                otherwise = f"The files change {', '.join(f'{name}.{index}' for index in lost)}" if held else rules.otherwise.reason
                told = rule.reason if rule.fidelity == ("approximated" if held else "dropped") else otherwise
                return Fault.of(TextureReason.APPROXIMATED if held else TextureReason.OMITTED, base.name, told, member=name)

            unstated = (name for name in self.properties if not (name in listing.sources or name in stated or listing.subchannels.get(name, ("",))[0] in stated))
            losses = (*(fault for name in unstated for fault in Fault.of(TextureReason.OMITTED, base.name, member=name)), *(fault for name in outcomes for fault in loss(name)))
            document, rough = packing.document(spans, sheets, base.name, frozenset(fault.member for fault in losses))
            graph = partial(atomic_write, base.with_name(f"{base.name}.mtlx"), writeToXmlString(document).encode())
            return completed(publish().map(paths.append) for publish in (*(sheet.output.publish for sheet in sheets), graph)).map(lambda _: (*losses, *rough))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _measured(plane: Plane, within: NDArray[numpy.bool_], /) -> NDArray[numpy.float64]:
    """Least, most, sum and number of the texels a mask holds in each lane, infinite the other way round where it holds none."""
    values, held = numpy.broadcast_arrays(plane, within)
    least, most = values.min(axis=(0, 1), where=held, initial=numpy.inf), values.max(axis=(0, 1), where=held, initial=-numpy.inf)
    return numpy.stack((least, most, values.sum(axis=(0, 1), where=held, dtype=numpy.float64), held.sum(axis=(0, 1))))


def _merged(bands: tuple[Mapping[str, NDArray[numpy.float64]], ...], /) -> dict[str, NDArray[numpy.float64]]:
    """Least, most and mean of each lane over the measures of every band."""
    rows = {name: numpy.stack([band[name] for band in bands]) for name in next(iter(bands), ())}
    return {name: numpy.stack((held[:, 0].min(axis=0), held[:, 1].max(axis=0), held[:, 2].sum(axis=0) / numpy.maximum(held[:, 3].sum(axis=0), 1.0))) for name, held in rows.items()}


def _spans(maps: MaterialMaps, shown: MaterialMaps, written: Mapping[str, Plane], changed: Mapping[str, NDArray[numpy.float64]], /) -> _Spans:
    """Measures the OpenPBR inputs of a surface as files share it out, all beside them, which its heights, its sky and its half metal join as they are, and what was written."""
    covered = numpy.broadcast_to(maps[COVERAGE] > 0.0, (*maps.extent, 1))
    surface, base, metalness = shown.openpbr(), maps["base_color"], maps["base_metalness"]
    apart = abs(base[..., :3] * base[..., 3:] - maps["conductor"][..., :3] * maps["conductor_weight"]) > 1.0 / 255.0
    around = {
        **surface.axes,
        **{name: shown[name] for name in SLOPES.values()},
        "height": maps.outermost,
        "beneath": beside(maps.outermost != maps["height"]),
        "visibility": maps["visibility"],
        "mixed": beside((metalness > 0.0) & (metalness < 1.0) & apart),
    }
    return *({name: _measured(plane, covered) for name, plane in planes.items()} for planes in (surface.terms, around, written)), changed


def _changed(name: str, maps: MaterialMaps, back: MaterialMaps, step: float, /) -> NDArray[numpy.float64]:
    """Measures where each lane of a property comes back more than a step away, as 1.

    A weight shows on every covered texel, what it weighs where it is above 0, the body where the texel is not all metal, and coverage in holes too.

    Returns:
        Measures over the texels where the property shows.
    """
    layer, index, _ = maps.listing.layers[name]
    apart, covered = beside(~(abs(back[name] - maps[name]) <= step)), maps[COVERAGE] > 0.0
    weights = numpy.arange(apart.shape[-1]) == (index if layer == name else -1)
    weighed = maps["base_metalness"] < 1.0 if name == "base_color" else index is None or maps[layer][..., index : index + 1] > 0.0
    return _measured(apart, numpy.asarray(name == COVERAGE or (covered & (weighed | weights))))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Delivery", "TextureProfile"]
