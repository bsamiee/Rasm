"""What wear and light do to film: dust, scratches, stains and gate weave, and light that leaked in."""

from collections.abc import Callable
from functools import partial, reduce
from typing import Annotated, Final, override

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.compositing.color.working_space import DisplayColor, SceneColor
from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, EffectScale, Mix, Prepared, Stage, StagedEffect
from rasm.compositing.effects.graphs import GraphInputs
from rasm.compositing.operations.filters import add_light
from rasm.compositing.operations.motion import Clock, RandomPattern
from rasm.compositing.operations.procedural import Perlin, TextureBasis
from rasm.compositing.preparation.planes import sampled_plane
from rasm.nodes.expressions.textures import MapRange, Noise, Voronoi
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, math, vector_math
from rasm.nodes.geometry.attributes import named_attribute, POSITION
from rasm.nodes.geometry.evaluation import evaluate_fields
from rasm.nodes.interfaces.sockets import PanelToggle
from rasm.rasters.arithmetic import smoothstep
from rasm.rasters.color.processors import Stops
from rasm.rasters.files.buffers import located, pixels
from rasm.rasters.frames import Raster, Rectangle, resampled
from rasm.rasters.sampling.integration import Estimate, footprints, Population, Precision
from rasm.rasters.sampling.noise import Seed, stream, Stripes
from rasm.records.faults import accumulated, combined, Outcome
from rasm.records.fields import AtLeastOne, NonNegative, Positive, Unit
from rasm.records.hashes import content_hash
from rasm.render.view_layers.passes import PassRequest

# --- [TYPES] ----------------------------------------------------------------------------


class Dust(msgspec.Struct, frozen=True, kw_only=True):
    """Dark and white specks, new with every pattern."""

    use: PanelToggle = True
    white: Annotated[Unit, msgspec.Meta(description="Share of white specks, printed from dust on the negative")] = 0.5
    specks: Population = Population(spacing=0.02, density=0.02, variation=1.0, spread=0.0, softness=0.3)

    def covered(self, raster: Raster, precision: Precision, pattern: int, *, seed: int) -> Outcome[NDArray[numpy.float64]]:
        """Returns coverage and white coverage of each pixel, one plane per error replicate."""
        draws = stream(Dust, pattern, seed)
        return self.specks.sampled(raster, lambda samples: numpy.stack(tuple(samples)), precision=precision, stream=draws, paint=lambda tone: float(tone < self.white))


class Scratches(msgspec.Struct, frozen=True, kw_only=True):
    """Vertical scratches that keep their place across the frame while they come and go."""

    use: PanelToggle = True
    count: Annotated[AtLeastOne, msgspec.Meta(description="Places across the frame a scratch can run")] = 3.0
    width: Annotated[NonNegative, msgspec.Meta(description="Widest scratch over greater frame side")] = 0.0008
    white: Annotated[Unit, msgspec.Meta(description="Share of white scratches")] = 0.7
    rate: Annotated[NonNegative, msgspec.Meta(description="How fast they come and go, in changes per frame of film")] = 0.05

    def covered(self, raster: Raster, extent: tuple[float, float], clock: float, *, seed: int) -> NDArray[numpy.float64]:
        """Returns coverage and white coverage of each pixel column."""
        stripes = Stripes(spacing=extent[0] / self.count, width=self.width)
        return stripes.coverage(raster, clock * self.rate, stream=stream(Scratches, seed), paint=lambda tone: float(tone < self.white))


class Hairs(msgspec.Struct, frozen=True, kw_only=True):
    """Curled hairs caught in the gate."""

    use: PanelToggle = False
    count: Annotated[NonNegative, msgspec.Meta(description="Hairs in the frame at once, on average")] = 1.0
    width: Annotated[NonNegative, msgspec.Meta(description="Hair width over greater frame side")] = 0.0012
    length: Annotated[Positive, msgspec.Meta(description="Hair length over greater frame side")] = 0.08
    curl: Annotated[NonNegative, msgspec.Meta(description="Bend of each hair over its length")] = 1.0
    white: Annotated[Unit, msgspec.Meta(description="Share of white hairs")] = 0.0
    rate: Annotated[NonNegative, msgspec.Meta(description="How fast they move, in changes per frame of film")] = 0.1

    def covered(self, namespace: str, extent: tuple[float, float], clock: float, points: NDArray[numpy.float64], *, seed: int) -> Outcome[NDArray[numpy.float64]]:
        """Returns coverage and white coverage at points in shares of the greater frame side, along the trimmed borders of bent cells."""
        cells = points / self.length
        layers = {"curl_x": stream(Hairs.curl, 0, seed), "curl_y": stream(Hairs.curl, 1, seed), "trim": stream(Hairs.length, seed)}
        columns = {name: numpy.column_stack((cells, numpy.full(len(cells), layer))) for name, layer in layers.items()}
        bend = Noise(scale=1.0, detail=0.0)

        def bordered(fields: tuple[NDArray[numpy.float32], ...]) -> Outcome[NDArray[numpy.float64]]:
            curl_x, curl_y, trim = fields
            curled = cells + self.curl * (2.0 * numpy.column_stack((curl_x, curl_y)) - 1.0)
            at = {"position": numpy.column_stack((curled, numpy.full(len(cells), clock * self.rate))), "w": numpy.full(len(cells), float(stream(Hairs, seed)))}
            kept, chance = smoothstep(numpy.clip((trim - 0.45) / 0.1, 0.0, 1.0)), self.count * self.length**2 / (extent[0] * extent[1])

            def covered(found: tuple[NDArray[numpy.float32], ...]) -> NDArray[numpy.float64]:
                border, color = found
                coverage = (border * self.length < self.width / 2.0) * (color[:, 0] < chance) * kept
                return numpy.column_stack((coverage, coverage * (color[:, 1] < self.white))).astype(numpy.float64)

            position = (POSITION, named_attribute("w"))
            return evaluate_fields(
                namespace,
                at,
                Voronoi(voronoi_dimensions="4D", feature="DISTANCE_TO_EDGE", scale=1.0).node(*position),
                Voronoi(voronoi_dimensions="4D", scale=1.0).node(*position, socket="Color", socket_type=bpy.types.NodeSocketColor),
            ).map(covered)

        return evaluate_fields(namespace, columns, *(bend.node(named_attribute(name, bpy.types.NodeSocketVector)) for name in columns)).bind(bordered)


class Weave(msgspec.Struct, frozen=True, kw_only=True):
    """Film wandering in the gate."""

    use: PanelToggle = True
    amplitude: Annotated[tuple[NonNegative, NonNegative], msgspec.Meta(description="Farthest shift across and up, over greater frame side")] = (0.0006, 0.0006)
    rate: Annotated[NonNegative, msgspec.Meta(description="How fast it wanders, in changes of direction per frame of film")] = 0.125

    def shift(self, namespace: str, clock: float, *, seed: int) -> Outcome[NDArray[numpy.float64]]:
        """Returns the shift of the film at a time, across and up."""
        at = numpy.array([(clock * self.rate, stream(Weave.amplitude, axis, seed), 0.0) for axis in range(2)], dtype=numpy.float64)
        wander = Noise(noise_dimensions="2D", scale=1.0, detail=0.0).node(POSITION)
        return evaluate_fields(namespace, {"position": at}, wander).map(lambda found: numpy.asarray(self.amplitude) * (2.0 * found[0].astype(numpy.float64) - 1.0))


class Gate(msgspec.Struct, frozen=True, kw_only=True):
    """Rounded opening the film is projected through, standing still while the film weaves."""

    use: PanelToggle = False
    inset: Annotated[NonNegative, msgspec.Meta(description="Distance from each frame edge over greater frame side")] = 0.02
    radius: Annotated[NonNegative, msgspec.Meta(description="Corner radius over greater frame side")] = 0.02
    feather: Annotated[NonNegative, msgspec.Meta(description="Width of the soft edge over greater frame side")] = 0.005
    roughness: Annotated[NonNegative, msgspec.Meta(description="Depth of the edge's bumps over greater frame side")] = 0.003
    color: Annotated[DisplayColor, msgspec.Meta(description="Display color outside the opening")] = (0.0, 0.0, 0.0, 1.0)
    edge: Noise = Noise(noise_type="RIDGED_MULTIFRACTAL", scale=2.5, detail=15.0, roughness=0.9, offset=1.0, gain=74.5, distortion=1.9)

    def opened(self, namespace: str, extent: tuple[float, float], points: NDArray[numpy.float64], *, seed: int) -> Outcome[NDArray[numpy.float64]]:
        """Returns the light passed at points in shares of the greater frame side, none through an opening inset to nothing."""
        middle = numpy.asarray(extent) / 2.0
        half = middle - self.inset
        shorter = float(half.min())
        if shorter <= 0.0:
            return Ok(numpy.zeros((len(points), 1), dtype=numpy.float64))
        radius = min(self.radius, shorter)
        beyond = numpy.abs(points - middle) - (half - radius)
        distance = numpy.linalg.norm(numpy.maximum(beyond, 0.0), axis=1) + numpy.minimum(beyond.max(axis=1), 0.0) - radius

        def passed(edge: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
            light = numpy.clip(0.5 - edge / self.feather, 0.0, 1.0) if self.feather > 0.0 else (edge < 0.0).astype(numpy.float64)
            return numpy.asarray(light[:, None], dtype=numpy.float64)

        if self.roughness == 0.0:
            return Ok(passed(distance))
        at = numpy.column_stack((points, numpy.full(len(points), stream(Gate, seed))))
        return evaluate_fields(namespace, {"position": at}, self.edge.node(POSITION)).map(lambda found: passed(distance + self.roughness * (2.0 * found[0].astype(numpy.float64) - 1.0)))


class FilmDamage(StagedEffect, frozen=True, kw_only=True):
    """Wears the picture like film run many times through a projector."""

    dust: Dust = Dust()
    scratches: Scratches = Scratches()
    hairs: Hairs = Hairs()
    weave: Weave = Weave()
    gate: Gate = Gate()
    pattern: RandomPattern = RandomPattern()
    clock: Clock = Clock(speed=24.0)

    @override
    def prepare(self, stage: Stage, /) -> Outcome[Option[Prepared]]:
        """Marks the film, moves it in the gate and projects it.

        Returns:
            The projected frame with the error of its pixel averages, taken from random points so fine marks neither flicker nor vanish between resolutions.
        """
        raster, camera = stage.rasters
        namespace, precision, clock, (seed, pattern) = stage.namespace, stage.precision, self.clock.timed(stage.scene), self.pattern.at(stage.scene)
        extent = (camera.bounds.right - camera.bounds.left, camera.bounds.top - camera.bounds.bottom)

        def kept[P: Dust | Scratches | Hairs | Gate](part: P, sample: Callable[[P], Outcome[NDArray[numpy.float64]]], *state: object) -> Outcome[Option[NDArray[numpy.float64]]]:
            """Plane of a part in use, computed once for the same settings, frame and pixels."""
            address = partial(content_hash, type(part), part, raster, extent, seed, *state)
            return sampled_plane(address, partial(sample, part)).map(Some) if part.use else Ok(NOTHING)

        def averaged(field: Callable[[NDArray[numpy.float64]], Outcome[NDArray[numpy.float64]]]) -> Outcome[NDArray[numpy.float64]]:
            return accumulated(footprints(field, raster, precision)).map(lambda planes: numpy.stack(planes, dtype=numpy.float64))

        def marked(plane: NDArray[numpy.float32], *marks: Option[NDArray[numpy.float64]]) -> NDArray[numpy.float32]:
            alpha = plane[..., 3:]
            layers = (layer for held in marks for layer in held.to_list())
            color = reduce(lambda shown, layer: shown * (1.0 - layer[..., :1]) + alpha * layer[..., 1:2], layers, plane[..., :3].astype(numpy.float64))
            shape = (precision.replicates, *plane.shape[:2])
            return numpy.concatenate((numpy.broadcast_to(color, (*shape, 3)), numpy.broadcast_to(alpha, (*shape, 1))), axis=-1, dtype=numpy.float32)

        def moved(film: NDArray[numpy.float32]) -> Outcome[NDArray[numpy.float32]]:
            def shifted(shift: NDArray[numpy.float64]) -> Outcome[NDArray[numpy.float32]]:
                across, up = shift.tolist()
                bounds = raster.bounds
                source = Raster(bounds=Rectangle(left=bounds.left + across, bottom=bounds.bottom + up, right=bounds.right + across, top=bounds.top + up), shape=raster.shape)
                return accumulated(resampled(replicate, source, raster) for replicate in film).map(lambda frames: numpy.stack(frames, dtype=numpy.float32))

            return self.weave.shift(namespace, clock, seed=seed).bind(shifted) if self.weave.use else Ok(film)

        def projected(film: NDArray[numpy.float32], opening: Option[NDArray[numpy.float64]]) -> Outcome[Option[Prepared]]:
            result, outside = film.astype(numpy.float64), numpy.asarray(self.gate.color[:3])
            shown = opening.map(lambda light: numpy.concatenate((result[..., :3] * light + outside * result[..., 3:] * (1.0 - light), result[..., 3:]), axis=-1)).default_value(result)
            estimate = Estimate.of(shown, precision)
            return located(estimate.value.astype(numpy.float32), stage.image).map(lambda image: Some(estimate.holding(image)))

        return (
            combined(
                pixels(stage.image),
                kept(self.dust, lambda part: part.covered(raster, precision, pattern, seed=seed), precision, pattern),
                kept(self.scratches, lambda part: Ok(part.covered(raster, extent, clock, seed=seed)), clock),
                kept(self.hairs, lambda part: averaged(partial(part.covered, namespace, extent, clock, seed=seed)), precision, clock),
            )
            .map(marked)
            .bind(moved)
            .bind(lambda film: kept(self.gate, lambda part: averaged(partial(part.opened, namespace, extent, seed=seed)), precision).bind(partial(projected, film)))
        )

    requested = PassRequest(precise=True)


class LightLeak(CompositorRecord, frozen=True, kw_only=True):
    """Warm light spilling in from one side of the frame.

    The light enters through the back of the film, where it reaches the red layer first, so a leak
    is red at its edge and turns orange, yellow and white as it grows stronger.
    """

    intensity: Annotated[Input[Stops], msgspec.Meta(description="Brightness at the edge of the frame in stops over white", extra={"usual": (-2.0, 4.0)})] = 1.5
    direction: Annotated[Input[float], msgspec.Meta(description="Side the light comes from, counterclockwise from the right", extra={"unit": "rad"})] = 0.0
    reach: Annotated[Input[NonNegative], msgspec.Meta(description="How far the light spills in, over greater frame side", extra={"usual": (0.05, 0.8)})] = 0.35
    color: Annotated[Input[SceneColor], msgspec.Meta(description="Scene-linear exposure of each layer")] = (1.0, 0.22, 0.03, 1.0)
    unevenness: Annotated[Input[Unit], msgspec.Meta(description="Share of the light the texture holds back")] = 0.8
    texture: TextureBasis = TextureBasis(perlin=Perlin(texture=Noise(noise_dimensions="4D", scale=1.5, detail=1.0), cut=MapRange(from_min=0.3, from_max=0.7, interpolation_type="SMOOTHSTEP")))
    drift: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Movement of the texture per clock unit, over greater frame side")] = (0.0, 0.1)
    evolution: Annotated[Input[float], msgspec.Meta(description="Change of the texture per clock unit")] = 0.3
    seed: Input[Seed] = 0
    clock: Clock = Clock()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Adds light falling from the farthest edge along the angle, broken up by the texture."""
        frame, time = inputs.space, self.clock.time()
        toward = combine_xyz(math("COSINE", self.direction), math("SINE", self.direction))
        edge = vector_math("DOT_PRODUCT", abs(toward), frame.extent) * 0.5
        inward = edge - vector_math("DOT_PRODUCT", frame.about(), toward)
        falling = smoothstep(math("SUBTRACT", 1.0, inward / self.reach, clamp=True))
        point = frame.point - vector_math("SCALE", self.drift, time)
        density, _ = self.texture.sampled(point, time * self.evolution, self.seed, stream=stream(LightLeak))
        light = falling * falling * (1.0 - (1.0 - density) * self.unevenness) * math("POWER", 2.0, self.intensity)
        return Ok(add_light(inputs.color, vector_math("SCALE", self.color, light)))

    requested = PassRequest(precise=True)


# --- [COMPOSITION] ----------------------------------------------------------------------

film_damage: Final = CompositorEffect(
    FilmDamage,
    category="Creative",
    mix=Mix.RESULT,
    scale=EffectScale.FINE,
    main=(FilmDamage.dust, Dust.specks, Population.density),
    synonyms=("damage", "dust", "speckles", "scratches", "hairs", "gate weave", "jitter", "projector", "aged", "grunge", "vintage", "old film"),
)

light_leak: Final = CompositorEffect(LightLeak, category="Creative", synonyms=("light leaks", "leak", "film leak", "flare", "vintage", "lomo", "holga", "burn"))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FilmDamage", "LightLeak", "film_damage", "light_leak"]
