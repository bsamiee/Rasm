"""Depth-layered particles with coverage, emitted light, iris blur, and shutter streaks."""

from collections.abc import Callable
from functools import partial
from itertools import chain, pairwise
from math import cos, exp2, floor, pi, sin, tau
from typing import Annotated, Final, override

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec
import numpy
from numpy.typing import ArrayLike, NDArray
import OpenImageIO
import PyOpenColorIO
import scipy
from scipy.sparse import csr_array
from scipy.spatial import cKDTree

from rasm.addons.lifecycle.identity import Identity
from rasm.compositing.effects.inputs import path_key, toggled
from rasm.compositing.effects.installation import CompositorEffect, precise
from rasm.compositing.effects.records import EffectScale, Mix, Prepared, Stage, StagedEffect
from rasm.compositing.operations.emission import colored, Emission, emission, Incandescence, spectra, SPECTRUM, Spectrum, spectrum, Tint
from rasm.compositing.operations.motion import Clock, origin, rate, Shutter
from rasm.compositing.operations.optics import IRIS
from rasm.compositing.operations.procedural import based, bases, Basis, drawn, Perlin, Voronoi
from rasm.image_data.color.views import working_space
from rasm.nodes.expressions.textures import Noise
from rasm.nodes.geometry.fields import POSITION, W
from rasm.nodes.geometry.sampling import sampled
from rasm.nodes.interfaces.declarations import Interface, InterfacePanel, record_interface
from rasm.nodes.interfaces.records import decoded, item_key
from rasm.rasters.color.processors import WorkingSpace
from rasm.rasters.files.buffers import located, pixels
from rasm.rasters.geometry.apertures import Aperture
from rasm.rasters.geometry.arithmetic import ARRAYS
from rasm.rasters.geometry.frames import Region
from rasm.rasters.geometry.lenses import fringed
from rasm.rasters.sampling.integration import Estimate, Population, Precision
from rasm.rasters.sampling.noise import Seed, stream, uniforms
from rasm.records.faults import accumulated, combined, Fault, joined, Outcome, Reason
from rasm.records.fields import AtLeastOne, Finite, NonNegative, Positive, Unit
from rasm.records.stores import content_hash

from .._cache import PLANES, sampled_plane

# --- [MODELS] ---------------------------------------------------------------------------


class Particles(StagedEffect, frozen=True, kw_only=True):
    """Rain, snow, sparks, dust, and stars laid out in depth order."""

    # --- [SETTINGS]

    incandescence: Annotated[Unit, msgspec.Meta(description="Blackbody share of emitted color")] = 0.0
    direction: Annotated[Finite, bpy.types.NodeSocketFloatAngle, msgspec.Meta(description="Particle travel direction")] = -pi / 2.0
    turbulence: Annotated[NonNegative, msgspec.Meta(description="Nearest layer sway over greater frame side")] = 0.0
    evolution: Annotated[Finite, msgspec.Meta(description="Signed wind field evolution per second")] = 0.0
    motion_blur: Annotated[bool, msgspec.Meta(description="Streaks each particle across scene shutter")] = True
    layers: Annotated[int, msgspec.Meta(ge=1, description="Depth layers ordered near to far")] = 3
    depth: Annotated[AtLeastOne, msgspec.Meta(description="Farthest layer distance over nearest")] = 4.0
    depth_variation: Annotated[Unit, msgspec.Meta(description="Random depth within each layer interval")] = 0.0
    focus: Annotated[Unit, msgspec.Meta(description="Focused depth between nearest and farthest layers")] = 1.0
    defocus: Annotated[NonNegative, msgspec.Meta(description="Blur radius per reciprocal depth difference")] = 0.0
    squeeze: Annotated[Positive, msgspec.Meta(description="Horizontal compression of particle outline")] = 1.0
    fringe: Annotated[float, msgspec.Meta(ge=-1.0, le=1.0, description="Channel radius shift, toward blue above zero")] = 0.0
    fade: Annotated[Unit, msgspec.Meta(description="Trail share fading toward tail")] = 0.0
    twinkle: Annotated[Unit, msgspec.Meta(description="Light share flickering over time")] = 0.0
    seed: Annotated[Seed, msgspec.Meta(description="Number selecting pattern")] = 0
    population: Population = Population()
    coverage: Spectrum | None = Tint()
    emission: Emission | None = None
    temperature: Incandescence = Incandescence()
    clock: Clock = Clock(speed=2.5)
    wind: Basis = Perlin(texture=Noise(noise_dimensions="4D", scale=3.2))
    iris: Aperture = Aperture()
    scintillation: Clock = Clock(speed=0.0)

    # --- [POPULATION]

    @property
    def shown(self) -> bool:
        """Whether the population can cover or light the frame through the iris."""
        return self.population.density > 0.0 and self.iris.obstruction < 1.0 and (self.coverage is not None or self.emission is not None)

    @property
    def heading(self) -> NDArray[numpy.float64]:
        """Unit travel direction."""
        return numpy.array((cos(self.direction), sin(self.direction)))

    @property
    def focal(self) -> float:
        """Depth scale of the focused depth."""
        return float(self.depth ** (-self.focus))

    def layered(
        self, bounds: Region, held: float, shutter: tuple[float, float], reach: float, rate: float
    ) -> tuple[NDArray[numpy.int64], NDArray[numpy.float64], NDArray[numpy.float64], NDArray[numpy.float64], NDArray[numpy.float64], NDArray[numpy.float64]]:
        """Draws occupied cells that can reach bounds across shutter, ordered near to far by depth then lattice key.

        Returns:
            Lattice keys, depth scales, centers, radii, gains, and tones of the occupied cells.
        """
        velocity, focal = self.heading * (self.clock.speed / rate), self.focal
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
        match self.turbulence, self.wind:
            case 0.0, _:
                return Ok(0.0)
            case _, Voronoi(cell_color=True) as wind:
                return combined(lambda bounds, color_bounds: swing(numpy.multiply.outer(bounds, color_bounds, dtype=numpy.float32)), wind.cut.bounds(), wind.feature_cells.color_bounds())
            case _, wind:
                return wind.cut.bounds().map(swing)

    # --- [INTEGRATION]

    def applied(
        self,
        identity: Identity,
        plane: OpenImageIO.ImageBuf,
        bounds: Region,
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
            identity: Extension owning the scratch trees evaluating wind, twinkle, and ramps.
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
        twinkle = self.twinkle if self.emission is not None else 0.0
        timing = (held, rate, shutter if self.motion_blur else (0.0, 0.0), self.scintillation.clock(frame, rate) if twinkle else 0.0)

        def composited(values: NDArray[numpy.float32]) -> Outcome[Estimate[OpenImageIO.ImageBuf]]:
            source = values.astype(numpy.float64)
            if not self.shown:
                return Ok(Estimate(value=plane, standard_error=numpy.zeros_like(source), precision=precision, replicates=numpy.broadcast_to(source, (precision.replicates, *source.shape))))

            def rendered(scatter: NDArray[numpy.float64]) -> Outcome[Estimate[OpenImageIO.ImageBuf]]:
                observations = source[None] * (1.0 - scatter[..., 3:4])
                estimate = Estimate.of(numpy.add(observations, scatter, out=observations), precision)
                return located(estimate.value.astype(numpy.float32), plane).map(lambda image: estimate.holding(value=image))

            return self._scattered(identity, bounds, (source.shape[0], source.shape[1]), timing, precision, linear_rgb, working).bind(rendered)

        return pixels(plane).bind(composited)

    def _scattered(
        self,
        identity: Identity,
        bounds: Region,
        shape: tuple[int, int],
        timing: tuple[float, float, tuple[float, float], float],
        precision: Precision,
        linear_rgb: PyOpenColorIO.Config | Callable[[Spectrum, NDArray[numpy.float64]], Outcome[NDArray[numpy.float64]]],
        working: WorkingSpace | str,
    ) -> Outcome[NDArray[numpy.float64]]:
        config: PyOpenColorIO.Config | None
        match linear_rgb:
            case PyOpenColorIO.Config():
                config, evaluate = linear_rgb, partial(spectrum, identity, config=linear_rgb, working=working)
            case _:
                config, evaluate = None, linear_rgb
        address = partial(content_hash, Particles, self, bounds, shape, timing, precision, providers=(numpy, scipy, PyOpenColorIO))

        def evaluated(reach: float) -> Outcome[NDArray[numpy.float64]]:
            held, rate, shutter, _ = timing
            keys, scales, centers, radii, gains, tones = self.layered(bounds, held, shutter, reach, rate)
            emission = self.emission
            paint = (self.coverage, emission.spectrum if emission is not None else None, self.temperature if emission is not None and self.incandescence else None)
            colors = accumulated(
                evaluate(request, tones) if request is not None and len(tones) else Ok(numpy.full((len(tones), 3), default, dtype=numpy.float64)) for request, default in zip(paint, (0.0, 0.0, 1.0))
            )

            def baked(parts: tuple[NDArray[numpy.float64], ...]) -> Outcome[NDArray[numpy.float64]]:
                coating, light, thermal = parts
                integrate = partial(self._integrated, identity, bounds, shape, timing, precision, reach, keys, scales, centers, radii, gains, coating, light, thermal)
                return sampled_plane(identity, partial(address, arrays=parts), integrate) if config is None else integrate()

            return colors.bind(baked)

        def build() -> Outcome[NDArray[numpy.float64]]:
            return self.reach.bind(evaluated)

        return sampled_plane(identity, lambda: address(config.getCacheID(), working), build) if config is not None else build()

    def _integrated(
        self,
        identity: Identity,
        bounds: Region,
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
        height, width = shape
        corner = (bounds.left, bounds.bottom)
        step = ((bounds.right - bounds.left) / width, (bounds.top - bounds.bottom) / height)
        speed, heading = self.clock.speed / rate, self.heading
        aperture = radii + self.defocus * numpy.abs(scales - self.focal)
        centers = rest + held * heading * speed * scales[:, None]
        extent = aperture * max(1.0, 1.0 / self.squeeze) + scales * (speed * max(abs(opening), abs(closing))) + 2.0**0.5 * (self.turbulence * scales * reach)
        nearer = overlapping_supports(centers, extent)
        squeeze = (self.squeeze, 1.0)
        channels = numpy.array(fringed(numpy.asarray(self.fringe), ARRAYS))
        profile_scale = aperture[:, None] * numpy.where(channels > 0.0, channels, 1.0)
        weight = pi * aperture**2 / self.squeeze / (step[0] * step[1])
        covered = gains[:, None] * numpy.pad(coating, ((0, 0), (0, 1)), constant_values=float(self.coverage is not None))
        emitted = numpy.zeros_like(light)
        twinkle = 0.0 if self.emission is None else self.twinkle
        if self.emission is not None and len(keys):
            unit_area, _ = self.iris.integral(self.population.softness, epsabs=precision.absolute, epsrel=precision.relative)
            flux = exp2(self.emission.intensity) * gains[:, None] * numpy.square(radii[:, None]) * (pi * self.squeeze / unit_area)
            numpy.divide(flux * light * (1.0 - self.incandescence + self.incandescence * thermal), numpy.square(aperture[:, None] * channels), out=emitted, where=channels > 0.0)

        fade = self.fade * (opening != closing)
        wind = tuple(drawn(self.wind, POSITION, W, origin(float(self.seed), float(stream(Particles.wind, axis))), NOTHING)[0] for axis in range(2)) if self.turbulence else ()
        flicker = Noise(noise_dimensions="4D", scale=1.0, detail=0.0).node(POSITION, W) if twinkle else None

        def moved(indices: NDArray[numpy.int32 | numpy.intp], times: NDArray[numpy.float64]) -> Outcome[NDArray[numpy.float64]]:
            depths = scales[indices, None]
            global_positions = rest[indices] + times[:, None] * heading * speed * depths
            positions = global_positions - corner
            if not wind or not len(indices):
                return Ok(positions)
            return (
                sampled(identity.manifest.id, {"position": numpy.pad(global_positions / depths, ((0, 0), (0, 1))), "w": self.evolution * times / rate}, *wind)
                .map(lambda fields: numpy.stack(fields, axis=-1, dtype=numpy.float64))
                .filter_with(lambda fields: bool(numpy.isfinite(fields).all()), partial(Fault.of, Reason.OUTSIDE, item_key(type(self), Particles.wind), member="finite density"))
                .map(lambda fields: positions + self.turbulence * depths * (2.0 * fields - 1.0))
            )

        def profile(indices: NDArray[numpy.int32 | numpy.intp], offsets: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
            x, y = numpy.moveaxis((offsets * squeeze)[:, None, :] / profile_scale[indices, :, None], -1, 0)
            return numpy.where(channels > 0.0, self.iris.profile(x, y, self.population.softness, ARRAYS), 0.0)

        def modulated(indices: NDArray[numpy.intp], times: NDArray[numpy.float64]) -> Outcome[NDArray[numpy.float64]]:
            if flicker is None or not len(indices):
                return Ok(numpy.ones(len(indices), dtype=numpy.float64))
            return sampled(identity.manifest.id, {"position": keys[indices].astype(numpy.float64), "w": scintillation_time + self.scintillation.speed / rate * (times - held)}, flicker).map(
                lambda fields: 1.0 - twinkle * fields[0].astype(numpy.float64)
            )

        def placed(
            observation: NDArray[numpy.float64], phases: NDArray[numpy.float64], times: NDArray[numpy.float64], offsets: NDArray[numpy.float64], moved_centers: NDArray[numpy.float64]
        ) -> Outcome[None]:
            positions = moved_centers.reshape(offsets.shape) + offsets
            owners, samples = numpy.nonzero(numpy.all((positions >= 0.0) & (positions < (width * step[0], height * step[1])), axis=-1))
            arrived, instants = positions[owners, samples], times[owners, samples]
            batch = width * phases.shape[1]
            edges = numpy.cumulative_sum(numpy.diff(nearer.indptr)[owners], dtype=numpy.intp, include_initial=True)
            cuts = numpy.union1d(numpy.arange(0, len(owners), batch), numpy.searchsorted(edges[1:], numpy.arange(batch, edges[-1], batch), side="right"))

            def spread(modulation: NDArray[numpy.float64], bounds: tuple[int, int]) -> Outcome[None]:
                start, stop = bounds
                span = slice(start, stop)
                indices, sample = owners[span], samples[span]
                point, near = nearer[indices, :].tocoo(copy=False).coords
                paths = start + point

                def deposited(occluding: NDArray[numpy.float64]) -> None:
                    transmittance = numpy.ones(stop - start, dtype=numpy.float64)
                    opacity = gains[near] * profile(near, arrived[paths] - occluding).mean(axis=-1)
                    numpy.multiply.at(transmittance, point, 1.0 - opacity)
                    response = profile(indices, offsets[indices, sample])
                    glow = numpy.pad(response * emitted[indices] * modulation[span, None], ((0, 0), (0, 1)))
                    contribution = response.mean(axis=-1, keepdims=True) * covered[indices] + glow
                    exposure = (1.0 - fade + fade * phases[indices, sample]) / (1.0 - fade / 2.0)
                    mass = weight[indices] / phases.shape[1] * exposure * transmittance
                    columns, rows = numpy.floor(arrived[span] / step).astype(numpy.intp).T
                    numpy.add.at(observation, (height - 1 - rows, columns), contribution * mass[:, None])

                return moved(near, instants[paths]).map(deposited)

            spans = pairwise(chain(map(int, cuts), (len(owners),)))
            return modulated(owners, instants).bind(lambda modulation: accumulated(map(partial(spread, modulation), spans))).map(lambda _: None)

        def replicate(observation: NDArray[numpy.float64], index: int) -> Outcome[None]:
            net = (precision.points(3, index) + uniforms(keys, stream(Precision, index), 3, seed=precision.seed)[:, None]) % 1.0
            phase = net[..., 2]
            times = held + opening + (closing - opening) * phase
            radius, angle = aperture[:, None] * numpy.sqrt(net[..., 0]), tau * net[..., 1]
            offsets = numpy.stack((radius * numpy.cos(angle) / self.squeeze, radius * numpy.sin(angle)), axis=-1)
            owners = numpy.repeat(numpy.arange(len(keys), dtype=numpy.intp), net.shape[1])
            return moved(owners, times.ravel()).bind(partial(placed, observation, phase, times, offsets))

        planes = numpy.zeros((precision.replicates, height, width, 4), dtype=numpy.float64)
        return accumulated(map(replicate, planes, range(precision.replicates))).map(lambda _: planes)

    # --- [RENDERING]

    requested = staticmethod(precise)

    @override
    def prepare(self, stage: Stage) -> Outcome[Option[Prepared]]:
        timing = Shutter.of(stage.scene)
        covered = toggled(stage.values, lambda: colored(stage.values, self.coverage or Tint(), COVERAGE), COVERAGE)
        light = self.emission or Emission()
        lit = toggled(
            stage.values,
            lambda: colored(stage.values, light.spectrum, EMISSION, SPECTRUM).bind(lambda held: decoded(msgspec.structs.replace(light, spectrum=held), stage.values, EMISSION.key)),
            EMISSION,
        )

        def rendered(record: Particles, coverage: Option[Spectrum], emission: Option[Emission], wind: Basis) -> Outcome[Estimate[OpenImageIO.ImageBuf]]:
            return msgspec.structs.replace(record, coverage=coverage.to_optional(), emission=emission.to_optional(), wind=wind).applied(
                stage.identity,
                stage.image,
                stage.rasters[0].bounds,
                frame=stage.scene.frame_current_final,
                rate=rate(stage.scene),
                shutter=(timing.opening * timing.length, (timing.opening + 1.0) * timing.length),
                precision=stage.precision,
                linear_rgb=stage.config,
                working=working_space(),
            )

        return joined(rendered, decoded(self, stage.values), covered, lit, based(stage.values, self.wind, WIND)).map(Some)


# --- [OPERATIONS] -----------------------------------------------------------------------


def overlapping_supports(centers: NDArray[numpy.float64], radii: NDArray[numpy.float64]) -> "csr_array[numpy.bool_, tuple[int, int]]":
    """Returns the nearer supports intersecting each farther support, in depth order."""
    candidates = cKDTree(centers).query_ball_point(centers, 2.0 * radii, return_sorted=False)
    count = len(centers)
    rows = numpy.repeat(numpy.arange(count), numpy.fromiter(map(len, candidates), dtype=numpy.intp, count=count))
    columns = numpy.fromiter(chain.from_iterable(candidates), dtype=numpy.intp, count=len(rows))
    difference = radii[rows] - radii[columns]
    larger = (difference > 0.0) | ((difference == 0.0) & (rows > columns))
    first, second = rows[larger], columns[larger]
    touching = numpy.linalg.vector_norm(centers[first] - centers[second], axis=1) <= radii[first] + radii[second]
    far, near = numpy.maximum(first[touching], second[touching]), numpy.minimum(first[touching], second[touching])
    return csr_array((numpy.ones(len(far), dtype=numpy.bool_), (far, near)), shape=(count, count))


def swing(values: ArrayLike) -> float:
    """Largest distance of cut values from the cut's middle, as a share of half the cut's range."""
    return float(numpy.abs(2.0 * numpy.asarray(values, dtype=numpy.float64) - 1.0).max())


# --- [INTERFACES] -----------------------------------------------------------------------

DEFAULTS: Final = Particles()
POPULATION: Final = InterfacePanel.of(item_key(Particles.population), DEFAULTS.population, description="Particle layout, size, and edge")
COVERAGE: Final = spectra(item_key(Particles.coverage), Tint(), "Scene-linear cover color by particle tone", Some(True))
EMISSION: Final = emission(item_key(Particles.emission), Emission(), "Light a particle adds", Some(False))
WIND: Final = bases(item_key(Particles.wind), DEFAULTS.wind, "Texture displacing each axis independently")

# --- [COMPOSITION] ----------------------------------------------------------------------

particles: Final = CompositorEffect(
    Particles,
    interface=Interface(
        inputs=record_interface(DEFAULTS).inputs,
        panels=(
            POPULATION,
            COVERAGE,
            EMISSION,
            InterfacePanel.of(item_key(Particles.temperature), DEFAULTS.temperature, description="Blackbody band multiplying emitted spectrum"),
            InterfacePanel.of(item_key(Particles.clock), DEFAULTS.clock),
            WIND,
            IRIS,
            InterfacePanel.of(item_key(Particles.scintillation), DEFAULTS.scintillation),
        ),
    ),
    mix=Mix.RESULT,
    scale=EffectScale.FINE,
    synonyms=("particles", "rain", "snow", "sparks", "dust", "stars", "bokeh", "embers", "scatter", "confetti"),
    main=path_key(POPULATION.socket(Population.density)),
    usual=(0.1, 0.9),
    registers=(PLANES,),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["particles"]
