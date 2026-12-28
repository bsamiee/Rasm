"""Rain, snow, sparks, dust and stars drifting between the lens and the scene."""

from functools import partial
from math import cos, exp2, floor, pi, sin, sqrt
from typing import Annotated, Final, override

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec
import numpy
from numpy.typing import ArrayLike, NDArray
import PyOpenColorIO
import scipy

from rasm.compositing.effects.declaration import CompositorEffect, EffectScale, Mix, Prepared, Stage, StagedEffect, stated
from rasm.compositing.operations.emission import Coloring, Incandescence, OptionalEmission, Spectrum, spectrum, SpectrumKind
from rasm.compositing.operations.motion import Clock, random_offset, Shutter
from rasm.compositing.operations.procedural import drawn, Perlin, TextureBasis, Voronoi
from rasm.compositing.preparation.planes import sampled_plane
from rasm.image_data.color import working_space
from rasm.nodes.expressions.textures import Noise
from rasm.nodes.expressions.values import Input
from rasm.nodes.geometry.evaluation import evaluate_fields
from rasm.nodes.geometry.fields import named_attribute, POSITION
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.interfaces.sockets import PanelToggle
from rasm.rasters.arithmetic import ARRAYS
from rasm.rasters.camera.lenses import Aperture, fringed, ThinLens
from rasm.rasters.color.processors import WorkingSpace
from rasm.rasters.files.buffers import located, pixels
from rasm.rasters.frames import Rectangle
from rasm.rasters.sampling.integration import Estimate, Population, Splats
from rasm.rasters.sampling.noise import Seed, stream, uniforms
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import AtLeastOne, Finite, NonNegative, Positive, Unit
from rasm.records.hashes import content_hash
from rasm.records.structs import ArrayRecord

# --- [TYPES] ----------------------------------------------------------------------------


class ParticleCover(Coloring, frozen=True, kw_only=True):
    """Color of particles that hide what lies behind them, as rain, snow and dust do."""

    use: PanelToggle = True
    kind: Annotated[Input[SpectrumKind], msgspec.Meta(description="What colors each particle, from the first of them to the last")] = SpectrumKind.TINT


class ParticleLens(ThinLens, frozen=True, kw_only=True):
    """Physical lens in meters. Sensor spans the greater frame side and the first layer begins at `nearest`."""

    use: PanelToggle = False
    nearest: Positive = 1.0
    focal_length: Positive = 0.05
    f_number: Positive = 2.8
    focus: Positive = 3.0
    sensor: Positive = 0.036


class Moment(msgspec.Struct, frozen=True, kw_only=True):
    """Frame the particles are drawn at.

    `traveled`, `gust` and `flicker` are the units of the clocks that move them, the wind and their light. `shutter` opens and closes in frames from the held one.
    """

    held: float
    rate: float
    shutter: tuple[float, float]
    traveled: float
    gust: float
    flicker: float


class Cells(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Particles that can reach the frame while the shutter is open, the nearest first, a row of every array for each. `keys` name them from frame to frame."""

    keys: NDArray[numpy.int64]
    scales: NDArray[numpy.float64]
    centers: NDArray[numpy.float64]
    radii: NDArray[numpy.float64]
    gains: NDArray[numpy.float64]
    tones: NDArray[numpy.float64]


class Particles(StagedEffect, frozen=True, kw_only=True):
    """Rain, snow, sparks, dust or stars in layers of depth, blurred by the lens and by their own motion."""

    population: Annotated[Population, msgspec.Meta(description="Number, spacing and size of the particles")] = Population()
    direction: Annotated[Finite, msgspec.Meta(description="Way they travel, counterclockwise from the right", extra={"unit": "rad"})] = -pi / 2.0
    layers: Annotated[int, msgspec.Meta(ge=1, description="Layers from near to far")] = 3
    depth: Annotated[AtLeastOne, msgspec.Meta(description="Distance of the farthest layer over the nearest")] = 4.0
    depth_variation: Annotated[Unit, msgspec.Meta(description="How far particles stray from their layer toward the next")] = 0.0
    turbulence: Annotated[NonNegative, msgspec.Meta(description="Sway of the nearest particles over greater frame side", extra={"usual": (0.0, 0.1)})] = 0.0
    focus: Annotated[Unit, msgspec.Meta(description="Depth in focus, the nearest layer at 0 and the farthest at 1")] = 1.0
    defocus: Annotated[NonNegative, msgspec.Meta(description="Blur away from that depth", extra={"usual": (0.0, 0.05)})] = 0.0
    lens: Annotated[ParticleLens, msgspec.Meta(description="Use the lens and the distance of each layer for defocus")] = ParticleLens()
    motion_blur: Annotated[bool, msgspec.Meta(description="Streak each particle while the scene's shutter is open")] = True
    fade: Annotated[Unit, msgspec.Meta(description="How much a streak fades toward its tail")] = 0.0
    twinkle: Annotated[Unit, msgspec.Meta(description="Share of the light that flickers")] = 0.0
    squeeze: Annotated[Positive, msgspec.Meta(description="Squeeze of an anamorphic lens, which narrows each particle")] = 1.0
    fringe: Annotated[float, msgspec.Meta(ge=-1.0, le=1.0, description="Color at the rim of each particle, toward blue above zero")] = 0.0
    incandescence: Annotated[Unit, msgspec.Meta(description="Share of the light that glows by temperature")] = 0.0
    seed: Seed = 0
    cover: ParticleCover = ParticleCover()
    emission: Annotated[OptionalEmission, msgspec.Meta(description="Light the particles give off, as sparks and stars do")] = OptionalEmission()
    temperature: Annotated[Incandescence, msgspec.Meta(description="Temperatures of that glow")] = Incandescence()
    clock: Clock = Clock(speed=2.5)
    wind: Annotated[TextureBasis, msgspec.Meta(description="Texture of the wind that sways them")] = TextureBasis(perlin=Perlin(texture=Noise(noise_dimensions="4D", scale=3.2)))
    iris: Annotated[Aperture, msgspec.Meta(description="Iris whose outline each particle takes")] = Aperture()
    scintillation: Annotated[Clock, msgspec.Meta(description="Speed of the flicker")] = Clock(speed=0.0)

    # --- [CHOICES]

    @property
    def coating(self) -> Spectrum | None:
        """Color of the particles as cover, none while they hide nothing."""
        return self.cover.spectrum if self.cover.use is True else None

    @property
    def light(self) -> tuple[Spectrum, float] | None:
        """Color of the light they give off and its brightness in stops, none while they give off none."""
        match self.emission:
            case OptionalEmission(use=True, intensity=int() | float() as intensity):
                return self.emission.spectrum, intensity
            case _:
                return None

    # --- [POPULATION]

    @property
    @override
    def has_preparation(self) -> bool:
        """Whether a particle can cover or light the frame through the iris."""
        return self.population.density > 0.0 and self.iris.obstruction < 1.0 and (self.coating is not None or self.light is not None)

    @property
    def heading(self) -> NDArray[numpy.float64]:
        """Unit travel direction."""
        return numpy.array((cos(self.direction), sin(self.direction)))

    @property
    def focal(self) -> float:
        """Depth scale of the focused depth."""
        return float(self.depth ** (-self.focus))

    def _blur(self, scales: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
        return self.lens.confusion(self.lens.nearest / scales, ARRAYS) if self.lens.use is True and self.lens.focus > self.lens.focal_length else self.defocus * numpy.abs(scales - self.focal)

    def moment(self, scene: bpy.types.Scene, /) -> Moment:
        """The scene's current frame, under its frame rate and shutter."""
        frame, shutter = scene.frame_current_final, Shutter.of(scene)
        opened = shutter.opening * shutter.length
        return Moment(
            held=self.clock.held(frame),
            rate=shutter.rate,
            shutter=(opened, opened + shutter.length) if self.motion_blur else (0.0, 0.0),
            traveled=self.clock.clock(frame, shutter.rate),
            gust=self.wind.clock.clock(frame, shutter.rate) if self.turbulence else 0.0,
            flicker=self.scintillation.clock(frame, shutter.rate) if self.twinkle and self.light is not None else 0.0,
        )

    def cells(self, bounds: Rectangle, moment: Moment, reach: float, /) -> Cells:
        """Draws the cells of every layer that hold a particle and can reach the frame, `reach` the farthest the wind takes one."""
        crop = numpy.array(((bounds.left, bounds.bottom), (bounds.right, bounds.top)))
        traveled = moment.traveled + self.clock.elapsed(1.0, moment.rate) * numpy.asarray(moment.shutter)

        def layer(index: int) -> Cells:
            midpoint = (index + 0.5) / self.layers
            near, far = (self.depth ** (-(midpoint + side * self.depth_variation / (2.0 * self.layers))) for side in (-1.0, 1.0))
            spacing = self.population.spacing * self.depth ** (-midpoint)
            extent = self.population.spacing * near * self.population.size / 2.0 + float(self._blur(numpy.array((near, far))).max())
            support, sway = numpy.array((extent / self.squeeze, extent)), self.turbulence * near * reach
            travel = numpy.outer((near, far), traveled).reshape(-1, 1) * self.heading
            limits = (crop - (travel.max(axis=0) + sway + support, travel.min(axis=0) - sway - support)) / spacing
            columns, rows = (numpy.arange(floor(start) - 1, floor(stop) + 1, dtype=numpy.int64) for start, stop in limits.T)
            places = numpy.stack(numpy.meshgrid(columns, rows), axis=-1).reshape(-1, 2)
            keys = numpy.column_stack((places, numpy.full(len(places), index, dtype=numpy.int64)))
            draws = uniforms(keys, stream(Particles), 7, seed=self.seed)
            kept = draws[:, 0] < self.population.density
            across, up = places[kept].T.astype(numpy.float64)
            occupied = draws[kept]
            scales = self.depth ** (-(midpoint + self.depth_variation * (occupied[:, 6] - 0.5) / self.layers))
            x, y, radii, gains = self.population.placed((across, up), tuple(occupied[:, :6].T), numpy.exp2, spacing=spacing, scale=scales)
            return Cells(keys=keys[kept], scales=scales, centers=numpy.column_stack((x, y)), radii=radii, gains=gains, tones=occupied[:, 3])

        layers = tuple(map(layer, range(self.layers)))
        order = numpy.argsort(numpy.concatenate([-held.scales for held in layers]), stable=True)
        return Cells(**{name: numpy.concatenate([getattr(held, name) for held in layers])[order] for name in Cells.__struct_fields__})

    @property
    def reach(self) -> Outcome[float]:
        """Largest wind displacement either side of the cut's middle as a share of the sway, zero without turbulence, cell color scaling the cut where it sets density."""
        match self.turbulence, self.wind.texture:
            case 0.0, _:
                return Ok(0.0)
            case _, Voronoi(cell_color=True) as wind:
                return combined(wind.cut.bounds(), wind.feature_cells.color_bounds()).map(lambda bounds, color_bounds: swing(numpy.multiply.outer(bounds, color_bounds, dtype=numpy.float32)))
            case _, wind:
                return wind.cut.bounds().map(swing)

    # --- [INTEGRATION]

    def scattered(self, stage: Stage, moment: Moment, working: WorkingSpace, reach: float, /) -> Outcome[NDArray[numpy.float64]]:
        """Draws the particles alone, as associated RGBA of each repeat of the sampling."""
        cells, light = self.cells(stage.rasters[0].bounds, moment, reach), self.light
        paint = (self.coating, None if light is None else light[0], self.temperature if light is not None and self.incandescence else None)
        colors = accumulated(
            spectrum(stage.namespace, request, cells.tones, config=stage.config, working=working)
            if request is not None and len(cells.tones)
            else Ok(numpy.full((len(cells.tones), 3), default, dtype=numpy.float64))
            for request, default in zip(paint, (0.0, 0.0, 1.0))
        )
        return colors.bind(lambda parts: self.integrated(stage, moment, reach, cells, *parts))

    def integrated(
        self, stage: Stage, moment: Moment, reach: float, cells: Cells, coating: NDArray[numpy.float64], light: NDArray[numpy.float64], thermal: NDArray[numpy.float64], /
    ) -> Outcome[NDArray[numpy.float64]]:
        """Follows every particle through the wind while the shutter is open, in its own colors of cover, light and glow."""
        keys, scales, rest, radii, gains = cells.keys, cells.scales, cells.centers, cells.radii, cells.gains
        held, rate, (opening, closing) = moment.held, moment.rate, moment.shutter
        speed, heading = self.clock.elapsed(1.0, rate), self.heading
        aperture = radii + self._blur(scales)
        coverage = gains * numpy.square(radii / aperture)
        channels = numpy.array(fringed(numpy.asarray(self.fringe), ARRAYS))
        emitted, emission = numpy.zeros_like(light), self.light
        if emission is not None and len(keys):
            unit_area, _ = self.iris.integral(self.population.softness, epsabs=stage.precision.absolute, epsrel=stage.precision.relative)
            flux = exp2(emission[1]) * gains[:, None] * numpy.square(radii[:, None]) * (pi * self.squeeze / unit_area)
            numpy.divide(flux * light * (1.0 - self.incandescence + self.incandescence * thermal), numpy.square(aperture[:, None] * channels), out=emitted, where=channels > 0.0)
        splats = Splats(
            keys=keys,
            centers=rest + moment.traveled * heading * scales[:, None],
            extents=aperture * max(1.0, 1.0 / self.squeeze) + scales * (speed * max(abs(opening), abs(closing))) + sqrt(2.0) * self.turbulence * reach * scales,
            radii=aperture,
            gains=coverage,
            cover=coverage[:, None] * numpy.column_stack((coating, numpy.full(len(coating), float(self.coating is not None)))),
            light=emitted,
        )
        wind = tuple(drawn(self.wind.texture, POSITION, named_attribute("w"), random_offset(self.wind.seed, float(stream(Particles.wind, axis))))[0] for axis in range(2)) if self.turbulence else ()
        noise = Noise(noise_dimensions="4D", scale=1.0, detail=0.0).node(POSITION, named_attribute("w"))
        drift, gusting = numpy.asarray(stated(self.wind.drift)) / rate, self.wind.clock.elapsed(1.0, rate)

        def moved(indices: NDArray[numpy.int32 | numpy.intp], times: NDArray[numpy.float64]) -> Outcome[NDArray[numpy.float64]]:
            depths = scales[indices, None]
            positions = rest[indices] + (moment.traveled + (times[:, None] - held) * speed) * heading * depths
            if not wind or not len(indices):
                return Ok(positions)
            return (
                evaluate_fields(
                    stage.namespace, {"position": numpy.column_stack((positions / depths - drift * times[:, None], numpy.zeros(len(positions)))), "w": moment.gust + gusting * (times - held)}, *wind
                )
                .map(lambda fields: numpy.stack(fields, axis=-1, dtype=numpy.float64))
                .filter_with(lambda fields: bool(numpy.isfinite(fields).all()), partial(Fault.of, Reason.OUTSIDE, item_key(type(self), Particles.wind), member="finite density"))
                .map(lambda fields: positions + self.turbulence * depths * (2.0 * fields - 1.0))
            )

        def profile(offsets: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
            x, y = numpy.moveaxis(offsets[:, None, :] / numpy.where(channels > 0.0, channels, 1.0)[:, None], -1, 0)
            return numpy.where(channels > 0.0, self.iris.profile(x, y, self.population.softness, ARRAYS), 0.0)

        def flicker(indices: NDArray[numpy.int32 | numpy.intp], times: NDArray[numpy.float64]) -> Outcome[NDArray[numpy.float64]]:
            return evaluate_fields(stage.namespace, {"position": keys[indices].astype(numpy.float64), "w": moment.flicker + self.scintillation.elapsed(1.0, rate) * (times - held)}, noise).map(
                lambda fields: 1.0 - self.twinkle * fields[0].astype(numpy.float64)
            )

        return splats.sampled(
            stage.rasters[0],
            moved,
            profile,
            precision=stage.precision,
            shutter=(held + opening, held + closing),
            fade=self.fade,
            squeeze=self.squeeze,
            flicker=flicker if emission is not None and self.twinkle else None,
        )

    # --- [RENDERING]

    @override
    def prepare(self, stage: Stage, /) -> Outcome[Option[Prepared]]:
        """Draws the particles over the picture, the nearer hiding the farther.

        Returns:
            The picture with the error of its pixels, none where no particle can show, or the faults of the image, the colors and the nodes.
        """
        moment, working, precision = self.moment(stage.scene), working_space(), stage.precision
        address = partial(content_hash, Particles, self, stage.rasters[0], moment, precision, stage.config.getCacheID(), working, providers=(numpy, scipy, PyOpenColorIO))

        def covered(plane: NDArray[numpy.float32], scatter: NDArray[numpy.float64]) -> Outcome[Option[Prepared]]:
            observations = plane[None].astype(numpy.float64) * (1.0 - scatter[..., 3:4])
            estimate = Estimate.of(numpy.add(observations, scatter, out=observations), precision)
            return located(estimate.value.astype(numpy.float32), stage.image).map(lambda image: Some(estimate.holding(value=image)))

        if not self.has_preparation:
            return Ok(NOTHING)
        return combined(pixels(stage.image), sampled_plane(address, lambda: self.reach.bind(partial(self.scattered, stage, moment, working)))).bind(covered)


# --- [OPERATIONS] -----------------------------------------------------------------------


def swing(values: ArrayLike) -> float:
    """Largest distance of cut values from the cut's middle, as a share of half the cut's range."""
    return float(numpy.abs(2.0 * numpy.asarray(values, dtype=numpy.float64) - 1.0).max())


# --- [COMPOSITION] ----------------------------------------------------------------------

particles: Final = CompositorEffect(
    Particles,
    category="Creative",
    mix=Mix.RESULT,
    scale=EffectScale.FINE,
    main=(Particles.population, Population.density),
    synonyms=("rain", "snow", "sparks", "dust", "stars", "bokeh", "embers", "scatter", "confetti", "weather", "ash", "fireflies"),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ParticleLens", "Particles", "particles"]
