"""Film grain multiplying light by a lognormal factor over tiled normal scores, and sensor noise of shot and read deviation on scene-linear light."""

import functools
from pathlib import Path
from typing import Final, override

import bpy
from expression import Ok, option, Some
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.compositing.color.transforms import space_item
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.inputs import path_key
from rasm.compositing.effects.installation import CompositorEffect, precise
from rasm.compositing.effects.records import CompositorRecord, EffectScale, Mix
from rasm.compositing.operations.coordinates import PixelGrid
from rasm.compositing.operations.filters import tiled
from rasm.compositing.operations.masks import luminance
from rasm.compositing.operations.motion import CLOCK, Clock, clocked, origin, SEED
from rasm.compositing.panels.fields import FilePath
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.image_data.images import read_image
from rasm.image_data.settings import ImageSettings
from rasm.nodes.controls.images import Generated
from rasm.nodes.expressions.array_api import EXPRESSIONS
from rasm.nodes.expressions.choices import equal, where
from rasm.nodes.expressions.terms import Expr, math, mixed, Term, vector, xyz
from rasm.nodes.expressions.textures import MapRange, WhiteNoise
from rasm.nodes.interfaces.declarations import Interface, InterfacePanel
from rasm.nodes.interfaces.menus import MenuItem
from rasm.nodes.interfaces.ports import Socket
from rasm.rasters.arithmetic import gaussian
from rasm.rasters.color.processors import GRAY
from rasm.rasters.files.images import read_file
from rasm.rasters.sampling.noise import blue_noise_tile, correlated, normal_scores, stream
from rasm.records.faults import combined, Outcome
from rasm.records.hashes import content_hash, ContentHash

# --- [VALUES] ---------------------------------------------------------------------------

TILES: Final = Ownership(kind=bpy.types.Image, key="grain_tile", persistence=Persistence.USED)
PROCEDURAL: Final = MenuItem(name="Procedural", description="Blue-noise grain standardized into a seamless tile")
SCAN: Final = MenuItem(name="Scan", description="Scanned grain image tiled over the frame")
GRANULARITY: Final = Socket(key="granularity", kind=bpy.types.NodeSocketFloat, description="Deviation of the log grain factor", min_value=0.0)
FILM: Final = InterfacePanel.of(
    "film",
    Interface(
        inputs=(
            Socket(key="field", kind=bpy.types.NodeSocketMenu, description="Procedural grain or scanned image", default_value=PROCEDURAL.name, items=(PROCEDURAL, SCAN)),
            Socket(key="size", kind=bpy.types.NodeSocketFloat, description="Grain diameter over greater frame side", min_value=0.0, default_value=0.00104),
            Socket(key="span", kind=bpy.types.NodeSocketFloat, description="Tile width over greater frame side", min_value=0.0, default_value=1.0),
            GRANULARITY,
            Socket(key="shadows", kind=bpy.types.NodeSocketFloatFactor, description="Grain weight below the shadow edge", default_value=1.0),
            Socket(key="midtones", kind=bpy.types.NodeSocketFloatFactor, description="Grain weight between the shadow and highlight bands", default_value=1.0),
            Socket(key="highlights", kind=bpy.types.NodeSocketFloatFactor, description="Grain weight above the highlight band", default_value=1.0),
            Socket(key="shadow_edge", kind=bpy.types.NodeSocketFloat, description="Luminance zeroing the shadow weight", min_value=0.0, default_value=0.09),
            Socket(key="midtone_span", kind=bpy.types.NodeSocketFloat, description="Luminance from the shadow edge to the highlight band", min_value=0.0, default_value=0.41),
            Socket(key="highlight_span", kind=bpy.types.NodeSocketFloat, description="Luminance from the highlight start to full weight", min_value=0.0, default_value=0.5),
        )
    ),
    description="Grain multiplying light by a lognormal factor, weighted by tone",
)
SENSOR: Final = InterfacePanel.of(
    "sensor",
    Interface(
        inputs=(
            Socket(key="shot", kind=bpy.types.NodeSocketFloat, description="Photon noise deviation at scene-linear gray", min_value=0.0, default_value=0.046875 * float(numpy.sqrt(GRAY))),
            Socket(key="read", kind=bpy.types.NodeSocketFloat, description="Signal-independent deviation", min_value=0.0),
        )
    ),
    description="Shot noise scaling with signal and constant read noise",
)
MEDIUM: Final = Socket(key="medium", kind=bpy.types.NodeSocketMenu, description="Film grain or sensor noise", default_value=FILM.item.name, items=(FILM.item, SENSOR.item))
CHROMA: Final = Socket(key="chroma", kind=bpy.types.NodeSocketFloatFactor, description="Per-channel noise share against shared noise")
GRAIN_CLOCK: Final = InterfacePanel.of(CLOCK.key, Clock(speed=24.0))

# --- [TYPES] ----------------------------------------------------------------------------


class Grain(CompositorRecord, frozen=True, kw_only=True):
    """Multiplicative film grain or additive sensor noise, the scanned grain image tiled over the frame when one is held."""

    scan: FilePath | None = None

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Builds the selected medium on straight scene-linear color, film over the tiled field and sensor over hashed normal draws."""
        field, size, span, granularity, shadows, midtones, highlights, shadow_edge, midtone_span, highlight_span = FILM.inputs
        shot, read_noise = map(shell.input, SENSOR.inputs)
        source, share = shell.color, shell.input(CHROMA)
        own, shared = math("SQRT", share), math("SQRT", 1.0 - share)
        deviation = shell.input(granularity)
        pattern = math("FLOOR", clocked(shell.input, GRAIN_CLOCK))

        def fielded(space: str) -> Outcome[Expr]:
            settings = ImageSettings(colorspace=space, alpha_mode="CHANNEL_PACKED")
            phase = vector("FRACTION", origin(shell.input(SEED), float(stream(Grain, FILM.key)), pattern))

            def developed(plane: NDArray[numpy.float32], key: ContentHash, name: str, extent: Expr, correlation: NDArray[numpy.float64]) -> Expr:
                content = Generated(ownership=TILES, content=key, name=name, pixels=lambda: Ok(Some(plane)), settings=settings)
                image = Expr(kind=bpy.types.CompositorNodeImage, content=Some(content), socket="Image", socket_type=bpy.types.NodeSocketColor)
                shift = vector("SCALE", phase, extent)
                scores = tiled(image, vector("MULTIPLY_ADD", shift, (1.0, 1.0, 0.0), shell.space.point), plane.shape[1] / extent, correlation)
                normal = vector("MULTIPLY_ADD", scores, own, scores["Alpha"] * shared)
                return vector("POWER", (numpy.e,) * 3, vector("MULTIPLY_ADD", normal, deviation, deviation * deviation * -0.5))

            tile, key, correlation = procedural_tile()
            procedural = developed(tile, key, "Grain Procedural", shell.input(size) * (tile.shape[1] / 2.0), correlation)

            def scanned(path: str) -> Outcome[Term]:
                held = content_hash(Grain, path.encode())
                return (
                    TILES
                    .find(shell.addon.manifest.id, content=Some(held))
                    .map(lambda image: read_image(image, shell.config).map(lambda file: file.pixels))
                    .default_with(lambda: read_file(Path(bpy.path.abspath(path)), shell.config, colorspace=Some(PyOpenColorIO.ROLE_DATA)).map(lambda image: _scanned_scores(image.pixels)))
                    .map(lambda values: developed(values, held, f"Grain {Path(path).name}", shell.input(span), correlated(values)))
                )

            return option.of_optional(self.scan).map(scanned).default_value(Ok((1.0, 1.0, 1.0))).map(lambda scan: shell.menu(field, cases={PROCEDURAL: procedural, SCAN: scan}).keyed("field"))

        def filmed(factor: Expr, level: Expr) -> Expr:
            def band(distance: Expr, width: Expr) -> Expr:
                return where(width > 0.0, MapRange(interpolation_type="SMOOTHSTEP").node(distance / width), distance > 0.0)

            low, middle, high, edge, middle_extent, high_extent = map(shell.input, (shadows, midtones, highlights, shadow_edge, midtone_span, highlight_span))
            toned = math("MULTIPLY_ADD", 1.0 - band(level, edge), low - middle, middle)
            weight = math("MULTIPLY_ADD", band(level - edge - middle_extent, high_extent), high - middle, toned).keyed("weight")
            return mixed(weight, source, factor, blend="MULTIPLY")

        def sensored(level: Expr) -> Expr:
            grid = PixelGrid.of(source)
            sited = vector("FLOOR", grid.base / grid.inverse) + origin(shell.input(SEED), float(stream(Grain, SENSOR.key)), pattern)
            draws = tuple(WhiteNoise(noise_dimensions="4D").node(sited, float(index)) for index in range(4))
            (common, red), (green, blue) = gaussian(draws[0], draws[1], EXPRESSIONS), gaussian(draws[2], draws[3], EXPRESSIONS)
            gain, floor = shot * shot / GRAY, read_noise * read_noise
            spread = vector("POWER", vector("MULTIPLY_ADD", vector("MAXIMUM", source, (0.0, 0.0, 0.0)), gain, floor), (0.5, 0.5, 0.5)).keyed("deviation")
            scatter = vector("SCALE", xyz(red, green, blue), own) * spread + common * shared * math("SQRT", math("MULTIPLY_ADD", math("MAXIMUM", level, 0.0), gain, floor))
            return where(equal(source["Alpha"], 0.0), source, vector("ADD", source, scatter))

        def built(level: Expr, factor: Expr) -> Expr:
            return shell.menu(MEDIUM, cases={FILM.item: filmed(factor, level), SENSOR.item: sensored(level)})

        return combined(luminance(shell.config, source), space_item(shell.config, PyOpenColorIO.ROLE_DATA).bind(fielded)).map(built)

    requested = staticmethod(precise)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _scanned_scores(plane: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
    """Standardizes scan color and shared grain into four packed channels."""
    color = plane[..., (0, 1, 2) if plane.shape[2] >= 3 else (0, 0, 0)]
    return normal_scores(numpy.dstack((color, color.mean(axis=2, dtype=numpy.float64))))


@functools.cache
def procedural_tile() -> tuple[NDArray[numpy.float32], ContentHash, NDArray[numpy.float64]]:
    """Seamless tile of four standardized normal blue-noise channels, the content key naming its packed image, and its neighbor correlations."""
    tile = normal_scores(blue_noise_tile(4))
    return tile, content_hash(Grain, arrays=(tile,)), correlated(tile)


# --- [COMPOSITION] ----------------------------------------------------------------------

grain: Final = CompositorEffect(
    Grain,
    mix=Mix.STRAIGHT,
    interface=Interface(inputs=(MEDIUM, CHROMA, SEED), panels=(FILM, SENSOR, GRAIN_CLOCK)),
    scale=EffectScale.FINE,
    synonyms=("grain", "film grain", "noise", "sensor noise", "iso", "texture", "analog", "35mm", "16mm", "halide"),
    main=path_key(FILM, GRANULARITY),
    usual=(0.0, 0.12),
    registers=(TILES,),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FILM", "GRANULARITY", "grain"]
