"""Restates baked texels in scene primaries and packs the varying lanes of each tile into images."""

from collections.abc import Callable, Generator, Mapping
from contextlib import ExitStack
from functools import reduce
from itertools import batched, islice
from pathlib import Path
from typing import Final, Self

from expression import Ok
from mathutils import Color
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ
from rasm.rasters.files.images import BandFile
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.faults import combined, completed, Outcome
from rasm.records.hashes import content_hash
from rasm.textures.materials.illumination import Illumination
from rasm.textures.materials.listing import Listing, Plane, Preset
from rasm.textures.materials.maps import beside, extremes, in_bands, MaterialFile, MaterialMaps, widest, Window

# --- [VALUES] ---------------------------------------------------------------------------

FACINGS: Final = ("geometry_normal", "geometry_coat_normal")
SIGNED: Final = frozenset({"fuzz_normal", "spread_normal", "excitation", "fluoresced", "subsurface_radius_scale", "flash_normal", "conductor_ior", "conductor_extinction", *FACINGS})
LOBES: Final = ("specular", "coat", "haze")
_HALF: Final = 2.0**-10
_SOURCE: Final = "material:source"

# --- [TYPES] ----------------------------------------------------------------------------


class Tiles(msgspec.Struct, frozen=True, eq=False):
    """Files of one bake restated on one scale, every tile stating the same properties.

    - `summary`: What they share
    - `reaches`: Least and most of each property over all tiles
    - `limits`: Value of each term that is the same everywhere, and 0 to 1 for one that varies somewhere
    """

    files: Mapping[int, MaterialFile]
    summary: MaterialMaps
    reaches: Mapping[str, Plane]
    limits: Mapping[str, Plane]
    white_luminance: float
    illumination: Illumination
    mesh_height: Callable[[MaterialFile], Outcome[Plane]] | None

    @classmethod
    def of(cls, files: Mapping[int, MaterialFile], white_luminance: float, illumination: Illumination, mesh_height: Callable[[MaterialFile], Outcome[Plane]] | None, /) -> Self:
        """Joins the limits that the files state."""
        summaries = tuple(file.summary for file in files.values())
        channels = summaries[0].listing.channels
        held = dict.fromkeys(name for summary in summaries for name in (*summary.values, *summary.limits))
        names = (name for name in held if not channels[name].derived or all(name in summary.values or name in summary.limits for summary in summaries))
        reaches = {name: widest(summary.reach(_present(summary, name)) for summary in summaries) for name in names}
        joined = cls(files, shared_summary(files), reaches, {}, white_luminance, illumination, mesh_height)
        return msgspec.structs.replace(joined, limits=joined.reached(reaches))

    def identity(self, tile: int, pack: tuple[str, ...], /) -> str:
        """Tells an image of a tile from any other: the bake, the lanes it holds, the terms they are among and what scales them."""
        shape = tuple((name, plane.shape[-1]) for name, plane in self.limits.items())
        scale = tuple(self.reaches[name].tolist() for name in ("transmission_color", "transmission_depth", "scattering", "thickness", "subsurface_radius_scale") if name in self.reaches)
        return content_hash(
            Tiles,
            self.illumination.lamps,
            self.files[tile].identity,
            pack,
            self.white_luminance,
            shape,
            scale,
            self.mesh_height is not None,
            arrays=(primaries(Color.from_rec709_linear_to_scene_linear),),
        ).hex()

    def restated(self, maps: MaterialMaps, /) -> dict[str, Plane]:
        """Terms of some texels of one tile."""
        held = msgspec.structs.replace(maps, values={name: maps[_present(maps, name)] for name in self.reaches}, limits=self.reaches)
        return restated(held, self.white_luminance, self.illumination) | ({} if self.mesh_height is None else {"mesh_height": held.outermost})

    def reached(self, reaches: Mapping[str, Plane], /) -> dict[str, Plane]:
        """Finds which terms vary where the properties a tile states reach some limits, from three texels at their ends with neighboring lanes apart in one."""

        def texels(least: Plane, most: Plane, /) -> Plane:
            return least[None, None] if (least == most).all() else numpy.stack((least, most, numpy.where(numpy.arange(least.size) % 2, most, least)))[:, None]

        planes = self.restated(MaterialMaps(self.summary.listing, {name: texels(*ends) for name, ends in reaches.items()}, (3, 1)))
        ends = numpy.array(((0.0,), (1.0,)), numpy.float32)
        return {name: plane[0].repeat(2, axis=0) if plane.shape[:2] == (1, 1) else ends.repeat(plane.shape[-1], axis=1) for name, plane in planes.items()}

    def stored(self, tile: int, wanted: Mapping[tuple[str, ...], tuple[Path, str]], texels: int, /) -> Generator[float, None, Outcome[None]]:
        """Writes some images of a tile in bands, one that holds a single value as one texel."""
        file, whole = self.files[tile], self.files[tile].summary.extent
        limits = self.reached({name: file.summary.reach(name) for name in self.reaches if name in file.summary.values or name in file.summary.limits})
        level = {pack: beside(*(limits[name][None, :1] for name in pack)) for pack in wanted if all((limits[name][0] == limits[name][1]).all() for name in pack)}
        coarse = self.mesh_height(file) if self.mesh_height is not None and any("mesh_height" in pack for pack in wanted.keys() - level.keys()) else Ok(None)

        def padded(plane: Plane, /) -> Plane:
            """Gives two lanes a third, as an image has one, three or four."""
            return beside(plane, numpy.zeros((1, 1, 1), numpy.float32)) if plane.shape[-1] == 2 else plane

        def opened(scope: ExitStack, pack: tuple[str, ...], path: Path, state: str, /) -> Outcome[tuple[tuple[str, ...], BandFile]]:
            lanes = max(3, count) if (count := sum(limits[name].shape[-1] for name in pack)) > 1 else 1
            made = BandFile.open(scope, path, (1, 1) if pack in level else whole, ("Y",) if lanes == 1 else tuple("RGBA"[:lanes]), {_SOURCE: state})
            return made.bind(lambda output: (output.write(0, padded(level[pack])) if pack in level else Ok(None)).map(lambda _: (pack, output)))

        def written(outputs: Mapping[tuple[str, ...], BandFile], window: Window, /) -> Generator[float, None, Outcome[Mapping[tuple[str, ...], BandFile]]]:
            def laid(maps: MaterialMaps, height: Plane | None, /) -> Outcome[object]:
                planes = self.restated(maps) | ({} if height is None else {"mesh_height": height[window.texels()]})
                rows = ((output, beside(*(planes[name] for name in pack), shape=maps.extent)) for pack, output in outputs.items() if pack not in level)
                return completed(output.write(window.top, padded(plane)) for output, plane in rows)

            yield 1.0
            return combined(file.maps(window=window), coarse).bind(laid).map(lambda _: outputs)

        with ExitStack() as scope:
            outputs = completed(opened(scope, pack, *place) for pack, place in wanted.items()).map(dict[tuple[str, ...], BandFile])
            done = yield from in_bands(whole, outputs, written, texels=texels)
            return done.bind(lambda held: completed(output.publish() for output in held.values())).map(lambda _: None)


class _Spectrum(msgspec.Struct, frozen=True):
    """Evenly spaced measurements in micrometers, read at the wavelengths of Blender's three metal bands."""

    shortest: float
    interval: float
    values: tuple[float, ...]

    @property
    def bands(self) -> Plane:
        wavelengths = self.shortest + self.interval * numpy.arange(len(self.values))
        return numpy.interp((0.65, 0.55, 0.45), wavelengths, self.values).astype(numpy.float32)[None, None, :]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [MAPS]


def measured(maps: MaterialMaps, terms: Mapping[str, Plane], /) -> dict[str, Plane]:
    """Uses a listed metal's index where nothing but a film lies on it, as the color of a film turns on the phase the metal sends back.

    A coat, a colored haze or a glow needs the full OpenPBR closure. Each band keeps the extinction measured there,
    as far as the color at the texel allows it, and takes the index that returns that color, which light of every
    wavelength makes. Three wavelengths alone show gold paler than the same gold beside it under a lacquer. An
    oxide veils its metal a little and lowers its share, so under a film a color within a twentieth is that metal's.
    Each texel decides by itself, so windows of one surface agree.

    Returns:
        Index and extinction in three bands, the share of the surface they cover and the metal left beside it, or nothing without a listed metal.
    """
    metal, edge = maps["conductor"], maps["edge_tint"]
    part = next((part for part in maps.listing.records if {"reflectance", "edge"} <= {control.path for control in part.controls}), None)
    covers = (maps[name][..., 3:] == 0.0 for name in ("coat_color", "fuzz_color", "emission_color"))
    exposed = reduce(numpy.logical_and, covers, (metal[..., 3:] > 0.0) & (maps["conductor_weight"] == 1.0) & (numpy.ptp(maps["haze"][..., :3], axis=-1, keepdims=True) == 0.0))
    if part is None or not exposed.any():
        return {}
    least, most = extremes(edge)
    within = numpy.where(maps["thin_film_weight"] > 0.0, 0.05, _HALF)

    def stated(preset: Preset, name: str, /) -> Plane:
        return numpy.array([[preset.values[name]]], numpy.float32)

    def matched(preset: Preset, /) -> NDArray[numpy.bool]:
        tinted, colored = (numpy.abs(plane - stated(preset, name)).max(axis=-1, keepdims=True) for plane, name in ((edge, "edge"), (metal[..., :3], "reflectance")))
        return numpy.asarray(exposed & (tinted <= _HALF) & (colored <= within), numpy.bool)

    listed = (preset for preset in part.settings if (least - _HALF <= stated(preset, "edge")).all() and (stated(preset, "edge") <= most + _HALF).all())
    found = tuple((under, preset, part.document(preset)) for preset in listed if (under := matched(preset)).any())
    if not found:
        return {}

    def bands(name: str, /) -> Plane:
        values = ((under, msgspec.convert(record[name], _Spectrum).bands) for under, _, record in found)
        _, first = next(values)
        return reduce(lambda held, row: numpy.where(row[0], row[1], held), values, first)

    covered = reduce(numpy.logical_or, (under for under, _, _ in found))
    color = numpy.where(covered, metal[..., :3], stated(found[0][1], "reflectance"))
    returned = numpy.clip(converted(color), 0.0, 1.0 - 2.0**-20)
    middle = (1.0 + returned) / (1.0 - returned)
    extinction = numpy.minimum(bands("extinction"), numpy.sqrt(middle**2 - 1.0))
    far = middle + numpy.sqrt(numpy.maximum(middle**2 - 1.0 - extinction**2, 0.0))
    index = numpy.where(bands("index") < middle, (1.0 + extinction**2) / far, far)
    shine = maps["specular_color"]
    return {
        "conductor_ior": index,
        "conductor_extinction": extinction,
        "conductor_share": numpy.where(covered, metal[..., 3:], 0.0),
        "base_metalness": numpy.where(covered, 0.0, terms["base_metalness"]),
        "specular_color": numpy.where(covered, converted(shine[..., :3]), terms["specular_color"]),
        "specular_weight": numpy.where(covered, shine[..., 3:], terms["specular_weight"]),
    }


def converted(color: Plane, /) -> Plane:
    """States a color of linear Rec.709 in the scene's own color space."""
    linear = primaries(Color.from_rec709_linear_to_scene_linear)
    return color if numpy.allclose(linear, numpy.eye(3), atol=1e-6) else numpy.maximum(color @ linear, 0.0)


def restated(maps: MaterialMaps, white_luminance: float, illumination: Illumination, /) -> dict[str, Plane]:
    """States a bake by the fields that take it, its colors in the scene's own color space and each highlight's stretch as double-angle UV axes.

    What the whole surface reaches decides which terms there are and how many lanes each has, so its windows agree.

    Returns:
        Planes by field, the share of a haze as a color where its bands differ and the color of a metal apart where a body beside it has another.
    """
    lights = tuple((float(BT709_RGB_TO_XYZ[1] @ lamp.light), lamp.direction) for lamp in illumination.lamps)
    surface, channels = maps.openpbr(white_luminance=white_luminance, lights=lights), maps.listing.channels
    body, metal, (least, most) = maps.reach("base_color"), maps.reach("conductor")[:, :3], maps.reach("base_metalness")
    linear = primaries(Color.from_rec709_linear_to_scene_linear)
    transform = None if numpy.allclose(linear, numpy.eye(3), atol=1e-6) else linear
    lit = illumination.colors(maps, surface, primaries=transform)
    parted = least[0] < 1.0 and most[0] > 0.0 and ("base_color" in lit or not numpy.array_equal(body[:, :3] * body[:, 3:], metal))
    share, bands, flashes = surface.haze[..., :3], maps.reach("haze"), maps.flashes
    terms = {**surface.terms, **({"base_color": maps.returned, "conductor_color": maps["conductor"][..., :3]} if parted else {}), **_clouded(maps, surface.terms), **lit}
    return {
        **{term: numpy.maximum(plane @ transform, 0.0) if transform is not None and plane.shape[-1] == 3 and term not in SIGNED else plane for term, plane in terms.items()},
        **{name: maps[name] for name, channel in channels.items() if channel.lanes == 1 and not channel.derived and not channel.inputs and name != "coat_height"},
        **{name: plane for name in ("coat_height", *FACINGS) if (plane := maps.sampled(name)) is not None},
        "haze": converted(share) if bands[1, 3] > 0.0 and numpy.ptp(bands[:, :3]) > 0.0 else share[..., :1],
        "haze_roughness": surface.haze[..., 3:],
        **({"flash": surface.flash[..., 3:4], "flash_normal": surface.flash[..., 4:7], "flash_coat": surface.flash[..., 7:]} if flashes else {}),
        **({"flash_color": converted(surface.flash[..., :3])} if flashes and (bands[:, :3] != 1.0).any() else {}),
        **({"fuzz_normal": surface.fuzz_normal} if maps.reach("fuzz_lean").any() and "fuzz_weight" in terms else {}),
        **({"spread_normal": surface.spread_normal} if maps.reach("spread_slope").any() and "subsurface_weight" in terms else {}),
        **({"shift_u": surface.displacement[..., :1], "shift_v": surface.displacement[..., 1:]} if maps.reach("displacement").any() else {}),
        "coat_thickness": maps.laid,
        "element": (maps["element"] @ numpy.array(((2.0**-32,), (2.0**-16,)))).astype(numpy.float32),
        **{f"{lobe}_{axis}": surface.axes[lobe][..., lane : lane + 1] for lobe in LOBES for lane, axis in enumerate(("cosine", "sine"))},
    }


def crossed(maps: MaterialMaps, /) -> tuple[NDArray[numpy.bool], Plane, Plane]:
    """Tells which texels have a body to cross, which a thin wall has not, and what it absorbs and scatters per meter and band."""
    depth, tiny = maps["transmission_depth"] * (maps["geometry_thin_walled"] < 0.5), numpy.finfo(numpy.float32).tiny
    optical = -numpy.log(numpy.clip(maps["transmission_color"][..., :3], tiny, 1.0))
    lost = optical / numpy.where(depth > 0.0, depth, numpy.inf)
    return depth > 0.0, lost * (1.0 - maps["scattering"]), lost * maps["scattering"]


def primaries(convert: Callable[[Color], Color], /) -> Plane:
    """The three primaries after a conversion of `Color`, one to a row, so one product converts any number of colors."""
    return numpy.array([convert(Color(axis))[:] for axis in numpy.eye(3).tolist()], numpy.float32)


def packs_of(limits: Mapping[str, Plane], listing: Listing, /) -> dict[tuple[str, ...], str]:
    """Lays the lanes that vary into images, three lanes with one more in the alpha and other lanes four to an image, with how each blends between texels. Whole numbers never do."""
    varying = tuple(name for name, (least, most) in limits.items() if (least != most).any())
    whole = tuple(name for name in varying if name in listing.channels and listing.channels[name].most == numpy.iinfo(numpy.uint16).max)
    tinted = tuple(name for name in varying if limits[name].shape[-1] == 3)
    others = (name for name in varying if name not in whole and name not in tinted)
    return {**{(name, *islice(others, 1)): "Linear" for name in tinted}, **dict.fromkeys(batched(others, 4), "Linear"), **dict.fromkeys(batched(whole, 4), "Closest")}


def _clouded(maps: MaterialMaps, terms: Mapping[str, Plane], /) -> dict[str, Plane]:
    """Takes the light that a clear body turns around inside from the share that passes through, where it differs over the surface.

    Cycles and EEVEE read no UV map inside a body, so its whole inside has the color and the cloud of one texel.
    What is the same everywhere is left to them.

    Returns:
        The share of clear body that lets light straight through, nothing where it stays as stated.
    """
    depth, thickness = maps["transmission_depth"], maps["thickness"]
    uneven = any(numpy.ptp(maps.reach(name)[:, :3], axis=0).any() for name in ("scattering", "transmission_color", "transmission_depth", "thickness"))
    if "transmission_weight" not in terms or not uneven or maps.reach("thickness")[1, 0] <= 0.0:
        return {}
    tiny = numpy.finfo(numpy.float32).tiny
    optical = (maps["scattering"] * -numpy.log(numpy.clip(maps["transmission_color"][..., :3], tiny, 1.0))).mean(axis=-1, keepdims=True)
    turns = (1.0 - terms.get("transmission_scatter_anisotropy", numpy.zeros((1, 1, 1)))) * optical * numpy.where(depth > 0.0, thickness / numpy.maximum(depth, tiny), 0.0)
    return {"transmission_weight": (terms["transmission_weight"] * numpy.exp(-turns)).astype(numpy.float32)}


# --- [TILES]


def shared_summary(files: Mapping[int, MaterialFile], /) -> MaterialMaps:
    """States what the files of one bake share, as the first of them does. More than one lie on a chart, whether or not they name it."""
    held = next(iter(files.values())).summary
    return held if len(files) == 1 else msgspec.structs.replace(held, uv_map=held.uv_map or "")


def stated_image(path: Path, /) -> str:
    """What an image file says it was made from, blank for one that is not there."""
    return Multilayer.read(path).map(lambda file: str(file.metadata().get(_SOURCE, ""))).default_value("") if path.is_file() else ""


def _present(maps: MaterialMaps, name: str, /) -> str:
    """Property that states one a tile leaves out, the height of the body for a coat it does not have."""
    return "height" if name == "coat_height" and maps.sampled(name) is None and name not in maps.limits else name


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
