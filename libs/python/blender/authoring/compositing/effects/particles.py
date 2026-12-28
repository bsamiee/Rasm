"""Rain, snow, sparks, dust and stars drifting between the lens and the scene."""

from collections.abc import Callable
from functools import partial
from math import cos, exp2, floor, pi, sin, sqrt
from typing import Annotated, Final, override

from expression import Ok, Option, Some
import msgspec
import numpy
from numpy.typing import ArrayLike, NDArray
import OpenImageIO
import PyOpenColorIO
import scipy

from rasm.addons.addon import Addon
from rasm.compositing.effects.declaration import CompositorEffect, EffectScale, Mix, Prepared, Stage, StagedEffect
from rasm.compositing.operations.emission import Coloring, Incandescence, OptionalEmission, Spectrum, spectrum, SpectrumKind
from rasm.compositing.operations.motion import Clock, origin, rate, Shutter
from rasm.compositing.operations.procedural import drawn, Perlin, TextureBasis, Voronoi
from rasm.compositing.preparation.planes import PLANES, sampled_plane
from rasm.image_data.color import working_space
from rasm.nodes.expressions.textures import Noise
from rasm.nodes.expressions.values import Input
from rasm.nodes.geometry.attributes import named_attribute, POSITION
from rasm.nodes.geometry.evaluation import evaluate_fields
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.interfaces.sockets import PanelToggle
from rasm.rasters.arithmetic import ARRAYS
from rasm.rasters.camera.lenses import Aperture, fringed
from rasm.rasters.color.processors import WorkingSpace
from rasm.rasters.files.buffers import located, pixels
from rasm.rasters.frames import Raster, Rectangle
from rasm.rasters.sampling.integration import Estimate, Population, Precision, Splats
from rasm.rasters.sampling.noise import Seed, stream, uniforms
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import AtLeastOne, Finite, NonNegative, Positive, Unit
from rasm.records.hashes import content_hash
from rasm.render.view_layers.passes import PassRequest

# --- [TYPES] ----------------------------------------------------------------------------


class ParticleCover(Coloring, frozen=True, kw_only=True):
    """Color of particles that hide what lies behind them, as rain, snow and dust do."""

    use: PanelToggle = True
    kind: Annotated[Input[SpectrumKind], msgspec.Meta(description="What colors each particle, from the first of them to the last")] = SpectrumKind.TINT


class Particles(StagedEffect, frozen=True, kw_only=True):
    """Rain, snow, sparks, dust or stars in layers of depth, blurred by the lens and by their own motion."""

    population: Annotated[Population, msgspec.Meta(description="Number, spacing and size of the particles")] = Population()
    direction: Annotated[Finite, msgspec.Meta(description="Way they travel, counterclockwise from the right", extra={"unit": "rad"})] = -pi / 2.0
    layers: Annotated[int, msgspec.Meta(ge=1, description="Layers from near to far")] = 3
    depth: Annotated[AtLeastOne, msgspec.Meta(description="Distance of the farthest layer over the nearest")] = 4.0
    depth_variation: Annotated[Unit, msgspec.Meta(description="How far particles stray from their layer toward the next")] = 0.0
    turbulence: Annotated[NonNegative, msgspec.Meta(description="Sway of the nearest particles over greater frame side", extra={"usual": (0.0, 0.1)})] = 0.0
    evolution: Annotated[Finite, msgspec.Meta(description="Change of the wind per second")] = 0.0
    focus: Annotated[Unit, msgspec.Meta(description="Depth in focus, the nearest layer at 0 and the farthest at 1")] = 1.0
    defocus: Annotated[NonNegative, msgspec.Meta(description="Blur away from that depth", extra={"usual": (0.0, 0.05)})] = 0.0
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
                return self.emission.spectrum, float(intensity)
            case _:
                return None

    # --- [POPULATION]

    @property
    def shown(self) -> bool:
        """Whether the population can cover or light the frame through the iris."""
        return self.population.density > 0.0 and self.iris.obstruction < 1.0 and (self.coating is not None or self.light is not None)

    @property
    def heading(self) -> NDArray[numpy.float64]:
        """Unit travel direction."""
        return numpy.array((cos(self.direction), sin(self.direction)))

    @property
    def focal(self) -> float:
        """Depth scale of the focused depth."""
        return float(self.depth ** (-self.focus))

    def layered(
        self, bounds: Rectangle, held: float, shutter: tuple[float, float], reach: float, rate: float
    ) -> tuple[NDArray[numpy.int64], NDArray[numpy.float64], NDArray[numpy.float64], NDArray[numpy.float64], NDArray[numpy.float64], NDArray[numpy.float64]]:
        """Draws occupied cells that can reach bounds across shutter, ordered near to far by depth then lattice key.

        Returns:
            Lattice keys, depth scales, centers, radii, gains, and tones of the occupied cells.
        """
        velocity, focal = self.heading * self.clock.elapsed(1.0, rate), self.focal
        crop = numpy.array(((bounds.left, bounds.bottom), (bounds.right, bounds.top)))
        times = held + numpy.asarray(shutter)

        def layer(
            index: int,
        ) -> tuple[NDArray[numpy.int64], NDArray[numpy.float64], NDArray[numpy.float64], NDArray[numpy.float64], NDArray[numpy.float64], NDArray[numpy.float64], NDArray[numpy.float64]]:
            midpoint = (index + 0.5) / self.layers
            near, far = (self.depth ** (-(midpoint + side * self.depth_variation / (2.0 * self.layers))) for side in (-1.0, 1.0))
            spacing = self.population.spacing * self.depth ** (-midpoint)
            extent = self.population.spacing * near * self.population.size / 2.0 + self.defocus * max(abs(near - focal), abs(far - focal))
            support, sway = numpy.array((extent / self.squeeze, extent)), self.turbulence * near * reach
            travel = numpy.outer((near, far), times).reshape(-1, 1) * velocity
            limits = (crop - (travel.max(axis=0) + sway + support, travel.min(axis=0) - sway - support)) / spacing
            columns, rows = (numpy.arange(floor(start) - 1, floor(stop) + 1, dtype=numpy.int64) for start, stop in limits.T)
            cells = numpy.stack(numpy.meshgrid(columns, rows), axis=-1).reshape(-1, 2)
            keys = numpy.column_stack((cells, numpy.full(len(cells), index, dtype=numpy.int64)))
            draws = uniforms(keys, stream(Particles), 7, seed=self.seed)
            kept = draws[:, 0] < self.population.density
            x_cells, y_cells = cells[kept].T.astype(numpy.float64)
            occupied = draws[kept]
            depths = midpoint + self.depth_variation * (occupied[:, 6] - 0.5) / self.layers
            scales = self.depth ** (-depths)
            x, y, radii, gains = self.population.placed((x_cells, y_cells), tuple(occupied[:, :6].T), numpy.exp2, spacing=spacing, scale=scales)
            return keys[kept], depths, scales, numpy.column_stack((x, y)), radii, gains, occupied[:, 3]

        keys, depths, scales, centers, radii, gains, tones = map(numpy.concatenate, zip(*map(layer, range(self.layers)), strict=True))
        order = numpy.argsort(depths, stable=True)
        return keys[order], scales[order], centers[order], radii[order], gains[order], tones[order]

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

    def applied(
        self,
        addon: Addon,
        plane: OpenImageIO.ImageBuf,
        bounds: Rectangle,
        *,
        frame: float,
        rate: float,
        shutter: tuple[float, float],
        precision: Precision,
        linear_rgb: PyOpenColorIO.Config | Callable[[Spectrum, NDArray[numpy.float64]], Outcome[NDArray[numpy.float64]]],
        working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR,
    ) -> Outcome[Estimate[OpenImageIO.ImageBuf]]:
        """Integrates particle supports along their shutter paths into the associated plane, nearer particles occluding farther ones.

        Args:
            addon: Extension owning the scratch trees evaluating wind, twinkle, and ramps.
            plane: Associated RGBA, rows top first.
            bounds: Data window in original camera units.
            frame: Scene frame the clocks hold.
            rate: Scene frames per second the clocks count in.
            shutter: Shutter opening and closing in frames from the held frame.
            precision: Sobol resolution and independent error replicates.
            linear_rgb: OCIO config for native spectrum evaluation or a callable evaluating scene-linear RGB at particle tones.
            working: Input RGB space for native spectral conversion.

        Returns:
            Estimated plane with replicate error, or image, color, and node evaluation faults. The image aliases the unchanged input when the population cannot contribute.
        """
        held = self.clock.held(frame)
        twinkle = 0.0 if self.light is None else self.twinkle
        timing = (held, rate, shutter if self.motion_blur else (0.0, 0.0), self.scintillation.clock(frame, rate) if twinkle else 0.0)

        def composited(values: NDArray[numpy.float32]) -> Outcome[Estimate[OpenImageIO.ImageBuf]]:
            source = values.astype(numpy.float64)
            if not self.shown:
                return Ok(Estimate(value=plane, standard_error=numpy.zeros_like(source), precision=precision, replicates=numpy.broadcast_to(source, (precision.replicates, *source.shape))))

            def rendered(scatter: NDArray[numpy.float64]) -> Outcome[Estimate[OpenImageIO.ImageBuf]]:
                observations = source[None] * (1.0 - scatter[..., 3:4])
                estimate = Estimate.of(numpy.add(observations, scatter, out=observations), precision)
                return located(estimate.value.astype(numpy.float32), plane).map(lambda image: estimate.holding(value=image))

            return self._scattered(addon, bounds, (source.shape[0], source.shape[1]), timing, precision, linear_rgb, working).bind(rendered)

        return pixels(plane).bind(composited)

    def _scattered(
        self,
        addon: Addon,
        bounds: Rectangle,
        shape: tuple[int, int],
        timing: tuple[float, float, tuple[float, float], float],
        precision: Precision,
        linear_rgb: PyOpenColorIO.Config | Callable[[Spectrum, NDArray[numpy.float64]], Outcome[NDArray[numpy.float64]]],
        working: WorkingSpace | str,
    ) -> Outcome[NDArray[numpy.float64]]:
        config: PyOpenColorIO.Config | None
        match linear_rgb:
            case PyOpenColorIO.Config():
                config, evaluate = linear_rgb, partial(spectrum, addon, config=linear_rgb, working=working)
            case _:
                config, evaluate = None, linear_rgb
        address = partial(content_hash, Particles, self, bounds, shape, timing, precision, providers=(numpy, scipy, PyOpenColorIO))

        def evaluated(reach: float) -> Outcome[NDArray[numpy.float64]]:
            held, rate, shutter, _ = timing
            keys, scales, centers, radii, gains, tones = self.layered(bounds, held, shutter, reach, rate)
            light = self.light
            paint = (self.coating, None if light is None else light[0], self.temperature if light is not None and self.incandescence else None)
            colors = accumulated(
                evaluate(request, tones) if request is not None and len(tones) else Ok(numpy.full((len(tones), 3), default, dtype=numpy.float64)) for request, default in zip(paint, (0.0, 0.0, 1.0))
            )

            def baked(parts: tuple[NDArray[numpy.float64], ...]) -> Outcome[NDArray[numpy.float64]]:
                coating, light, thermal = parts
                integrate = partial(self._integrated, addon, bounds, shape, timing, precision, reach, keys, scales, centers, radii, gains, coating, light, thermal)
                return sampled_plane(addon, partial(address, arrays=parts), integrate) if config is None else integrate()

            return colors.bind(baked)

        def build() -> Outcome[NDArray[numpy.float64]]:
            return self.reach.bind(evaluated)

        return sampled_plane(addon, lambda: address(config.getCacheID(), working), build) if config is not None else build()

    def _integrated(
        self,
        addon: Addon,
        bounds: Rectangle,
        shape: tuple[int, int],
        timing: tuple[float, float, tuple[float, float], float],
        precision: Precision,
        reach: float,
        keys: NDArray[numpy.int64],
        scales: NDArray[numpy.float64],
        rest: NDArray[numpy.float64],
        radii: NDArray[numpy.float64],
        gains: NDArray[numpy.float64],
        coating: NDArray[numpy.float64],
        light: NDArray[numpy.float64],
        thermal: NDArray[numpy.float64],
    ) -> Outcome[NDArray[numpy.float64]]:
        held, rate, (opening, closing), scintillation_time = timing
        speed, heading = self.clock.elapsed(1.0, rate), self.heading
        aperture = radii + self.defocus * numpy.abs(scales - self.focal)
        channels = numpy.array(fringed(numpy.asarray(self.fringe), ARRAYS))
        emitted, emission = numpy.zeros_like(light), self.light
        if emission is not None and len(keys):
            unit_area, _ = self.iris.integral(self.population.softness, epsabs=precision.absolute, epsrel=precision.relative)
            flux = exp2(emission[1]) * gains[:, None] * numpy.square(radii[:, None]) * (pi * self.squeeze / unit_area)
            numpy.divide(flux * light * (1.0 - self.incandescence + self.incandescence * thermal), numpy.square(aperture[:, None] * channels), out=emitted, where=channels > 0.0)
        splats = Splats(
            keys=keys,
            centers=rest + held * heading * speed * scales[:, None],
            extents=aperture * max(1.0, 1.0 / self.squeeze) + scales * (speed * max(abs(opening), abs(closing))) + sqrt(2.0) * self.turbulence * reach * scales,
            radii=aperture,
            gains=gains,
            cover=gains[:, None] * numpy.column_stack((coating, numpy.full(len(coating), float(self.coating is not None)))),
            light=emitted,
        )
        wind = tuple(drawn(self.wind.texture, POSITION, named_attribute("w"), origin(float(self.seed), float(stream(Particles.wind, axis))))[0] for axis in range(2)) if self.turbulence else ()
        noise = Noise(noise_dimensions="4D", scale=1.0, detail=0.0).node(POSITION, named_attribute("w"))

        def moved(indices: NDArray[numpy.int32 | numpy.intp], times: NDArray[numpy.float64]) -> Outcome[NDArray[numpy.float64]]:
            depths = scales[indices, None]
            positions = rest[indices] + times[:, None] * heading * speed * depths
            if not wind or not len(indices):
                return Ok(positions)
            return (
                evaluate_fields(addon.manifest.id, {"position": numpy.column_stack((positions / depths, numpy.zeros(len(positions)))), "w": self.evolution * times / rate}, *wind)
                .map(lambda fields: numpy.stack(fields, axis=-1, dtype=numpy.float64))
                .filter_with(lambda fields: bool(numpy.isfinite(fields).all()), partial(Fault.of, Reason.OUTSIDE, item_key(type(self), Particles.wind), member="finite density"))
                .map(lambda fields: positions + self.turbulence * depths * (2.0 * fields - 1.0))
            )

        def profile(offsets: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
            x, y = numpy.moveaxis(offsets[:, None, :] / numpy.where(channels > 0.0, channels, 1.0)[:, None], -1, 0)
            return numpy.where(channels > 0.0, self.iris.profile(x, y, self.population.softness, ARRAYS), 0.0)

        def flicker(indices: NDArray[numpy.int32 | numpy.intp], times: NDArray[numpy.float64]) -> Outcome[NDArray[numpy.float64]]:
            return evaluate_fields(addon.manifest.id, {"position": keys[indices].astype(numpy.float64), "w": scintillation_time + self.scintillation.elapsed(1.0, rate) * (times - held)}, noise).map(
                lambda fields: 1.0 - self.twinkle * fields[0].astype(numpy.float64)
            )

        return splats.sampled(
            Raster(bounds=bounds, shape=shape),
            moved,
            profile,
            precision=precision,
            shutter=(held + opening, held + closing),
            fade=self.fade,
            squeeze=self.squeeze,
            flicker=flicker if emission is not None and self.twinkle else None,
        )

    # --- [RENDERING]

    requested = PassRequest(precise=True)

    @override
    def prepare(self, stage: Stage, /) -> Outcome[Option[Prepared]]:
        """Draws the particles over the picture, at the scene's own frame, frame rate and shutter."""
        shutter, scene = Shutter.of(stage.scene), stage.scene
        return self.applied(
            stage.addon,
            stage.image,
            stage.rasters[0].bounds,
            frame=scene.frame_current_final,
            rate=rate(scene),
            shutter=(shutter.opening * shutter.length, (shutter.opening + 1.0) * shutter.length),
            precision=stage.precision,
            linear_rgb=stage.config,
            working=working_space(),
        ).map(Some)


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
    registers=(PLANES,),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Particles", "particles"]
