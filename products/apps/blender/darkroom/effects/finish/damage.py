"""Projected film damage: speckles, scratches, and hairs integrated over each pixel's footprint, gate weave, and a stationary rough projector aperture."""

from collections.abc import Callable
from functools import partial, reduce
from typing import Annotated, Final, override

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO

from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.nodes.interface import decoded, Interface, InterfacePanel
from rasm.blender.nodes.sampling import column, POSITION, sampled, W
from rasm.blender.nodes.textures import Noise, Voronoi
from rasm.blender.render.compositor.effects import CompositorEffect, CompositorRecord, EffectScale, Mix, precise, Prepared, Stage
from rasm.blender.render.compositor.inputs import path_key, toggled, value
from rasm.blender.render.compositor.motion import CLOCK, Clock, rate, SEED
from rasm.imaging.files.buffers import checked, located, pixels
from rasm.imaging.geometry.arithmetic import smoothstep
from rasm.imaging.geometry.frames import Raster
from rasm.imaging.sampling.integration import Estimate, footprints, Population, Precision
from rasm.imaging.sampling.tiles import Seed, stream, uniforms
from rasm.records.faults import accumulated, joined, Outcome, paired
from rasm.records.fields import AtLeastOne, NonNegative, Positive, Unit
from rasm.records.stores import content_hash

from .._cache import PLANES

# --- [TYPES] ----------------------------------------------------------------------------

type Parts = tuple[Option[Speckles], Option[Scratches], Option[Hairs], Option[Weave], Option[Gate]]

# --- [MODELS] ---------------------------------------------------------------------------


class Speckles(msgspec.Struct, frozen=True, kw_only=True):
    """Independent opaque or translucent black and white film spots."""

    population: Population = Population(spacing=0.02, density=0.02, variation=1.0, spread=0.0, softness=0.3)
    white: Annotated[Unit, msgspec.Meta(description="Share of white spots")] = 0.5

    def covered(self, raster: Raster, precision: Precision, clock: float, *, seed: int) -> Outcome[NDArray[numpy.float64]]:
        """Returns spot and white spot coverage replicates over each pixel, the spots redrawn per whole clock unit."""
        return self.population.sampled(
            raster, lambda samples: numpy.stack(tuple(samples)), precision=precision, stream=stream(Speckles, int(numpy.floor(clock)), seed), paint=lambda tone: float(tone < self.white)
        )


class Scratches(msgspec.Struct, frozen=True, kw_only=True):
    """Vertical film scratches with fixed horizontal sites and evolving presence."""

    count: Annotated[AtLeastOne, msgspec.Meta(description="Scratch cells across frame width")] = 3.0
    width: Annotated[NonNegative, msgspec.Meta(description="Scratch width over greater frame side")] = 0.0008
    white: Annotated[Unit, msgspec.Meta(description="Share of white scratches")] = 0.7
    rate: Annotated[NonNegative, msgspec.Meta(description="Presence evolution in cells per clock unit")] = 0.05

    def covered(self, raster: Raster, extent: tuple[float, float], clock: float, *, seed: int) -> NDArray[numpy.float64]:
        """Integrates every scratch stripe over its nearest-cell ownership at the held clock height across each displayed pixel column.

        Args:
            raster: Displayed pixel grid.
            extent: Displayed frame width and height.
            clock: Held film clock.
            seed: Seed selecting the scratch sites.

        Returns:
            `(columns, 2)` mean coverage and white coverage, alike down each column.
        """
        scale = self.count / extent[0]
        height, radius = clock * self.rate, self.width * scale / 2.0
        start, step = raster.bounds.left * scale, raster.step[0] * scale
        columns = numpy.arange(raster.shape[1], dtype=numpy.float64)
        lefts, rights = start + columns * step, start + (columns + 1.0) * step
        first, last, row = int(numpy.floor(lefts[0])), int(numpy.floor(rights[-1])), int(numpy.floor(height))
        strips = numpy.arange(first, last + 1, dtype=numpy.int64)
        xs, ys = numpy.arange(first - 1, last + 2, dtype=numpy.int64), numpy.arange(row - 1, row + 2, dtype=numpy.int64)
        grid = numpy.stack(numpy.meshgrid(xs, ys, indexing="ij"), axis=-1)
        grid_draws = uniforms(grid.reshape(-1, 2), stream(Scratches, seed), 2).reshape(len(xs), 3, 2)
        window = numpy.arange(len(strips))[:, None] + numpy.arange(3)[None, :]
        cells, draws = grid[window].reshape(len(strips), 9, 2), grid_draws[window].reshape(len(strips), 9, 2)
        sites = cells + draws
        x, y, other_x, other_y = sites[:, :, 0, None], sites[:, :, 1, None], sites[:, None, :, 0], sites[:, None, :, 1]
        coefficient = 2.0 * (other_x - x)
        bound = other_x**2 + other_y**2 - x**2 - y**2 - 2.0 * height * (other_y - y)
        cut = bound / numpy.where(coefficient == 0.0, 1.0, coefficient)
        upper = numpy.minimum(numpy.minimum((strips + 1).astype(numpy.float64)[:, None], sites[:, :, 0] + radius), numpy.where(coefficient > 0.0, cut, numpy.inf).min(axis=2))
        lower = numpy.maximum(numpy.maximum(strips.astype(numpy.float64)[:, None], sites[:, :, 0] - radius), numpy.where(coefficient < 0.0, cut, -numpy.inf).max(axis=2))
        cell_x, cell_y, other_cx, other_cy = cells[:, :, 0, None], cells[:, :, 1, None], cells[:, None, :, 0], cells[:, None, :, 1]
        earlier = (other_cx < cell_x) | ((other_cx == cell_x) & (other_cy < cell_y))
        excluded = ((coefficient == 0.0) & ((bound < 0.0) | ((bound == 0.0) & earlier))).any(axis=2)
        active = (~excluded) & (upper > lower)
        low, high = lower[active], upper[active]
        weights = numpy.column_stack((numpy.ones(len(low), dtype=numpy.float64), draws[:, :, 1][active] < self.white))
        overlap = numpy.maximum(0.0, numpy.minimum(rights[:, None], high[None, :]) - numpy.maximum(lefts[:, None], low[None, :]))
        return numpy.asarray((overlap @ weights) / (rights - lefts)[:, None], dtype=numpy.float64)


class Hairs(msgspec.Struct, frozen=True, kw_only=True):
    """Curled, trimmed Voronoi cell edges drawn as film hairs."""

    count: Annotated[NonNegative, msgspec.Meta(description="Nominal strand density")] = 1.0
    width: Annotated[NonNegative, msgspec.Meta(description="Hair width over greater frame side")] = 0.0012
    white: Annotated[Unit, msgspec.Meta(description="Share of white hairs")] = 0.0
    length: Annotated[Positive, msgspec.Meta(description="Strand cell scale over greater frame side")] = 0.08
    curl: Annotated[NonNegative, msgspec.Meta(description="Curl displacement in strand lengths")] = 1.0
    rate: Annotated[NonNegative, msgspec.Meta(description="Strand evolution in cells per clock unit")] = 0.1

    def sampled(self, identity: Identity, points: NDArray[numpy.float64], extent: tuple[float, float], clock: float, *, seed: int) -> Outcome[NDArray[numpy.float64]]:
        """Returns curled, density-selected, trimmed hair coverage and white coverage at displayed points, cells evolving along the clock.

        Args:
            identity: Extension owning the scratch trees evaluating the noise.
            points: Displayed greater-side XY coordinates.
            extent: Displayed frame width and height in the same units.
            clock: Held film clock.
            seed: Seed selecting the strands.

        Returns:
            Coverage and white coverage columns, or the faults of the noise evaluation.
        """
        cells = points / self.length
        planes = {
            name: numpy.column_stack((cells, numpy.full(len(cells), stream(*parts, seed)))) for name, parts in (("curl_x", (Hairs.curl, 0)), ("curl_y", (Hairs.curl, 1)), ("trim", (Hairs.length,)))
        }
        bend = Noise(scale=1.0, detail=0.0)

        def edged(fields: tuple[NDArray[numpy.float32], ...]) -> Outcome[NDArray[numpy.float64]]:
            curl_x, curl_y, trim = fields
            curled = cells + self.curl * numpy.column_stack((2.0 * curl_x - 1.0, 2.0 * curl_y - 1.0))
            at = {"position": numpy.column_stack((curled, numpy.full(len(cells), clock * self.rate))), "w": numpy.full(len(cells), float(stream(Hairs, seed)))}
            kept = smoothstep(numpy.clip((trim - 0.45) / 0.1, 0.0, 1.0))

            def covered(found: tuple[NDArray[numpy.float32], ...]) -> NDArray[numpy.float64]:
                edges, color = found
                coverage = (edges * self.length < self.width / 2.0) * (color[:, 0] < self.count * self.length**2 / (extent[0] * extent[1])) * kept
                return numpy.column_stack((coverage, coverage * (color[:, 1] < self.white))).astype(numpy.float64)

            return sampled(
                identity,
                at,
                Voronoi(voronoi_dimensions="4D", feature="DISTANCE_TO_EDGE", scale=1.0).node(POSITION, W),
                Voronoi(voronoi_dimensions="4D", scale=1.0).node(POSITION, W, socket="Color", socket_type=bpy.types.NodeSocketColor),
            ).map(covered)

        return sampled(identity, planes, *(bend.node(column(name, bpy.types.NodeSocketVector)) for name in planes)).bind(edged)


class Weave(msgspec.Struct, frozen=True, kw_only=True):
    """Film displacement through the projector gate."""

    amplitude: Annotated[tuple[NonNegative, NonNegative], msgspec.Meta(description="Largest displacement per axis as a frame share")] = (0.0006, 0.0006)
    rate: Annotated[NonNegative, msgspec.Meta(description="Displacement evolution in cells per clock unit")] = 0.125

    def shifted(self, identity: Identity, clock: float, *, seed: int) -> Outcome[NDArray[numpy.float64]]:
        """Returns independently drawn horizontal and vertical displayed displacement of the film at the held clock."""
        at = numpy.array([(clock * self.rate, stream(Weave.amplitude, axis, seed), 0.0) for axis in range(2)], dtype=numpy.float64)
        return sampled(identity, {"position": at}, Noise(noise_dimensions="2D", scale=1.0, detail=0.0).node(POSITION)).map(
            lambda found: numpy.asarray(self.amplitude) * (2.0 * found[0].astype(numpy.float64) - 1.0)
        )


class Gate(msgspec.Struct, frozen=True, kw_only=True):
    """Stationary rounded projector aperture with a rough, feathered edge."""

    inset: Annotated[NonNegative, msgspec.Meta(description="Inset from each frame edge over greater frame side")] = 0.02
    radius: Annotated[NonNegative, msgspec.Meta(description="Corner radius inside inset")] = 0.02
    feather: Annotated[NonNegative, msgspec.Meta(description="Edge transition width")] = 0.005
    roughness: Annotated[NonNegative, msgspec.Meta(description="Largest edge displacement")] = 0.003
    color: Annotated[tuple[float, float, float, float], bpy.types.NodeSocketColor, msgspec.Meta(description="Display color outside aperture")] = (0.0, 0.0, 0.0, 1.0)
    edge: Noise = Noise(noise_type="RIDGED_MULTIFRACTAL", scale=2.5, detail=15.0, roughness=0.9, offset=1.0, gain=74.5, distortion=1.9)

    def sampled(self, identity: Identity, points: NDArray[numpy.float64], extent: tuple[float, float], *, seed: int) -> Outcome[NDArray[numpy.float64]]:
        """Returns rough rounded-aperture coverage at displayed points before pixel integration.

        Args:
            identity: Extension owning the scratch tree evaluating the edge noise.
            points: Displayed greater-side XY coordinates.
            extent: Displayed frame width and height in the same units.
            seed: Seed selecting the edge.

        Returns:
            Aperture coverage, zero once the inset leaves no aperture, or the faults of the noise evaluation.
        """
        center = numpy.asarray(extent) / 2.0
        remaining = center - self.inset
        shorter = float(numpy.min(remaining))
        radius = min(self.radius, shorter)
        excess = numpy.abs(points - center) - (remaining - radius)
        distance = numpy.linalg.norm(numpy.maximum(excess, 0.0), axis=1) + numpy.minimum(numpy.max(excess, axis=1), 0.0) - radius

        def covered(found: tuple[NDArray[numpy.float32], ...]) -> NDArray[numpy.float64]:
            rough = distance + self.roughness * (2.0 * found[0].astype(numpy.float64) - 1.0)
            coverage: NDArray[numpy.float64] = numpy.clip(0.5 - rough / self.feather, 0.0, 1.0) if self.feather > 0.0 else (rough < 0.0).astype(numpy.float64)
            return coverage[:, None]

        return (
            sampled(identity, {"position": numpy.column_stack((points, numpy.full(len(points), stream(Gate, seed))))}, self.edge.node(POSITION)).map(covered)
            if shorter > 0.0
            else Ok(numpy.zeros((len(points), 1), dtype=numpy.float64))
        )


class Damage(CompositorRecord, frozen=True, kw_only=True):
    """Film marks and weave behind a stationary projector aperture, rendered on the CPU before the graph reads them."""

    @property
    @override
    def prepared(self) -> Callable[[Stage], Outcome[Option[Prepared]]]:
        """Marks captured film with its projector damage."""

        def prepared(stage: Stage) -> Outcome[Option[Prepared]]:
            """Marks captured film in original camera units, weaves it through the gate, and estimates the result with its numerical error.

            Args:
                stage: Captured film, entry values, camera frame, scene, and precision.

            Returns:
                Damaged film estimate, or the faults of the entry values, mark integrals, and warp.
            """
            values, identity, source, precision = stage.values, stage.identity, stage.image, stage.precision
            raster, camera = stage.rasters
            extent = (camera.bounds.right - camera.bounds.left, camera.bounds.top - camera.bounds.bottom)

            def part[T: msgspec.Struct](panel: InterfacePanel, record: T) -> Outcome[Option[T]]:
                return toggled(values, partial(decoded, record, values, panel.key), panel)

            def damaged(plane: NDArray[numpy.float32], seed: int, clock: float, parts: Parts) -> Outcome[Option[Prepared]]:
                speckles, scratches, hairs, weave, gate = parts

                def sampled_field(field: Callable[[NDArray[numpy.float64]], Outcome[NDArray[numpy.float64]]]) -> Outcome[NDArray[numpy.float64]]:
                    return accumulated(footprints(field, raster, precision)).map(lambda planes: numpy.stack(planes, dtype=numpy.float64))

                def baked[T: msgspec.Struct](part: Option[T], sampled: Callable[[T], Outcome[NDArray[numpy.float64]]], *state: object) -> Outcome[Option[NDArray[numpy.float64]]]:
                    return part.map(lambda held: PLANES.resolved(identity, content_hash(type(held), held, raster, extent, seed, *state), lambda: sampled(held)).map(Some)).default_value(Ok(NOTHING))

                def composited(*fields: Option[NDArray[numpy.float64]]) -> Outcome[Option[Prepared]]:
                    *marks, aperture = fields
                    shape = (precision.replicates, *plane.shape)
                    alpha = plane[..., 3:]
                    color = reduce(
                        lambda shown, layer: shown * (1.0 - layer[..., :1]) + alpha * layer[..., 1:2], (layer for held in marks for layer in held.to_list()), plane[..., :3].astype(numpy.float64)
                    )
                    film = numpy.concatenate((numpy.broadcast_to(color, (*shape[:-1], 3)), numpy.broadcast_to(alpha, (*shape[:-1], 1))), axis=-1, dtype=numpy.float32)

                    def warped(shift: NDArray[numpy.float64]) -> Outcome[NDArray[numpy.float32]]:
                        transform = (1.0, 0.0, 0.0, 0.0, 1.0, 0.0, float(shift[0] / raster.step[0]), float(-shift[1] / raster.step[1]), 1.0)
                        return accumulated(
                            located(replicate, source).bind(lambda image: checked(OpenImageIO.ImageBufAlgo.warp(image, transform, "triangle", 2.0, wrap="clamp"))).bind(pixels) for replicate in film
                        ).map(lambda replicates: numpy.stack(replicates, dtype=numpy.float32))

                    def gated(shown: NDArray[numpy.float32]) -> Outcome[Option[Prepared]]:
                        result = shown.astype(numpy.float64)

                        def projected(opening: NDArray[numpy.float64], bezel: Gate) -> NDArray[numpy.float64]:
                            rgb, opacity = result[..., :3], result[..., 3:4]
                            outside = numpy.asarray(bezel.color[:3])
                            return numpy.concatenate((rgb * opening + outside * opacity * (1.0 - opening), opacity), axis=-1)

                        estimate = Estimate.of(aperture.map2(projected, gate).default_value(result), precision)
                        return located(estimate.value.astype(numpy.float32), source).map(lambda image: Some(estimate.holding(image)))

                    return weave.map(lambda held: held.shifted(identity, clock, seed=seed).bind(warped)).default_value(Ok(film)).bind(gated)

                return joined(
                    composited,
                    baked(speckles, lambda held: held.covered(raster, precision, clock, seed=seed), precision, int(numpy.floor(clock))),
                    baked(scratches, lambda held: Ok(held.covered(raster, extent, clock, seed=seed)), clock),
                    baked(hairs, lambda held: sampled_field(lambda points: held.sampled(identity, points, extent, clock, seed=seed)), precision, clock),
                    baked(gate, lambda held: sampled_field(lambda points: held.sampled(identity, points, extent, seed=seed)), precision),
                )

            return joined(
                damaged,
                pixels(source),
                value(values, Seed, SEED),
                decoded(Clock(), values, FILM_CLOCK.key).map(lambda held: held.clock(stage.scene.frame_current, rate(stage.scene))),
                paired(part(SPECKLES, Speckles()), part(SCRATCHES, Scratches()), part(HAIRS, Hairs()), part(WEAVE, Weave()), part(GATE, Gate())),
            )

        return prepared

    requested = staticmethod(precise)


# --- [COMPOSITION] ----------------------------------------------------------------------

FILM_CLOCK: Final = InterfacePanel.of(CLOCK.key, Clock(speed=24.0))
SPECKLES: Final = InterfacePanel.of("speckles", Speckles(), toggle=Some(True))
SCRATCHES: Final = InterfacePanel.of("scratches", Scratches(), toggle=Some(True))
HAIRS: Final = InterfacePanel.of("hairs", Hairs(), toggle=Some(False))
WEAVE: Final = InterfacePanel.of("weave", Weave(), toggle=Some(True))
GATE: Final = InterfacePanel.of("gate", Gate(), toggle=Some(False))
damage: Final = CompositorEffect(
    Damage,
    interface=Interface(inputs=(SEED,), panels=(FILM_CLOCK, SPECKLES, SCRATCHES, HAIRS, WEAVE, GATE)),
    mix=Mix.RESULT,
    scale=EffectScale.FINE,
    synonyms=("damage", "film damage", "dust", "speckles", "scratches", "hairs", "weave", "gate", "projector", "aged", "grunge", "vintage"),
    main=path_key(SPECKLES.socket(Speckles.population, Population.density)),
    usual=(0.005, 0.15),
    registers=(PLANES,),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Gate", "Hairs", "Scratches", "Speckles", "Weave", "damage"]
