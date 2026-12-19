"""Soft points in depth layers covering the frame or emitting light, integrated over pixels, the iris, and the scene shutter with ordered occlusion and content-hashed scatter plane caching."""

from collections import OrderedDict
from collections.abc import Callable
from contextlib import nullcontext
from functools import cache, partial
from itertools import accumulate, islice
from math import cos, exp2, floor, pi, sin, tau
from typing import Annotated, Final, override

import bpy
from expression import NOTHING, Ok, Option, Some
from expression.collections import seq
import msgspec
import numpy
from numpy.typing import ArrayLike, NDArray
import OpenImageIO
import PyOpenColorIO
import scipy
from scipy.spatial import cKDTree

from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.data.lifecycle.registration import Resource
from rasm.blender.nodes.expressions import POSITION, sampled, W
from rasm.blender.nodes.interface import decoded, fielded, Interface, InterfacePanel, item_key
from rasm.blender.nodes.textures import Noise
from rasm.blender.render.compositor.effects import CompositorEffect, CompositorRecord, EffectScale, Mix, path_key, precise, Prepared, Stage, toggled
from rasm.blender.render.compositor.filters import colored, Emission, emission, Incandescence, spectra, SPECTRUM, Spectrum, spectrum, Tint
from rasm.blender.render.compositor.geometry import based, bases, Basis, drawn, Perlin, Voronoi
from rasm.blender.render.compositor.optics import Clock, IRIS, origin, rate, Shutter
from rasm.imaging.files.buffers import located, pixels
from rasm.imaging.geometry.frames import Region
from rasm.imaging.geometry.lenses import Aperture, fringed
from rasm.imaging.sampling.integration import Estimate, Population, Precision, transmitted
from rasm.imaging.sampling.tiles import Seed, stream, uniforms
from rasm.records import accumulated, AtLeastOne, combined, content_hash, ContentHash, Fault, Finite, NonNegative, Outcome, Positive, Reason, Unit

# --- [CONSTANTS] ------------------------------------------------------------------------

SCATTER_CACHE_ENTRIES: Final = 16
SCATTER_CACHE_BYTES: Final = 256 * 1024 * 1024
SCATTER_CACHE: Final = Resource[OrderedDict[ContentHash, NDArray[numpy.float64]]](made=lambda _: nullcontext(OrderedDict()), renewed=Some(lambda _: OrderedDict()))

# --- [MODELS] ---------------------------------------------------------------------------


class Particles(CompositorRecord, frozen=True, kw_only=True):
    """Soft points in depth layers covering frame or emitting light: rain, snow, sparks, dust, and stars, every field an entry input the CPU render decodes, the wind basis and coverage ramp holding their node settings."""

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

        def layer(
            index: int,
        ) -> tuple[NDArray[numpy.int64], NDArray[numpy.float64], NDArray[numpy.float64], NDArray[numpy.float64], NDArray[numpy.float64], NDArray[numpy.float64], NDArray[numpy.float64]]:
            midpoint = (index + 0.5) / self.layers
            near, far = (self.depth ** (-(midpoint + side * self.depth_variation / (2.0 * self.layers))) for side in (-1.0, 1.0))
            spacing = self.population.spacing * self.depth ** (-midpoint)
            extent = self.population.spacing * near * self.population.size / 2.0 + self.defocus * max(abs(near - focal), abs(far - focal))
            support = numpy.array((extent / self.squeeze, extent))
            travel = numpy.outer((near, far), held + numpy.asarray(shutter)).reshape(-1, 1) * velocity
            low, high = travel.min(axis=0) - self.turbulence * near * reach - support, travel.max(axis=0) + self.turbulence * near * reach + support
            columns = numpy.arange(floor((bounds.left - high[0]) / spacing) - 1, floor((bounds.right - low[0]) / spacing) + 1, dtype=numpy.int64)
            rows = numpy.arange(floor((bounds.bottom - high[1]) / spacing) - 1, floor((bounds.top - low[1]) / spacing) + 1, dtype=numpy.int64)
            cells = numpy.stack(numpy.meshgrid(columns, rows), axis=-1).reshape(-1, 2)
            keys = numpy.column_stack((cells, numpy.full(len(cells), index, dtype=numpy.int64)))
            draws = uniforms(keys, stream(Particles), 7, seed=self.seed)
            kept = draws[:, 0] < self.population.density
            depths = midpoint + self.depth_variation * (draws[kept, 6] - 0.5) / self.layers
            scales = self.depth ** (-depths)
            x, y, radii, gains = self.population.placed(
                (cells[kept, 0].astype(numpy.float64), cells[kept, 1].astype(numpy.float64)), tuple(draws[kept, :6].T), numpy.exp2, spacing=spacing, scale=scales
            )
            return keys[kept], depths, scales, numpy.column_stack((x, y)), radii, gains, draws[kept, 3]

        layers = tuple(map(layer, range(self.layers)))
        keys = numpy.concatenate([part[0] for part in layers])
        depths = numpy.concatenate([part[1] for part in layers])
        scales = numpy.concatenate([part[2] for part in layers])
        centers = numpy.concatenate([part[3] for part in layers])
        radii = numpy.concatenate([part[4] for part in layers])
        gains = numpy.concatenate([part[5] for part in layers])
        tones = numpy.concatenate([part[6] for part in layers])
        order = numpy.lexsort((keys[:, 0], keys[:, 1], keys[:, 2], depths))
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
        linear_rgb: Callable[[Spectrum, NDArray[numpy.float64]], Outcome[NDArray[numpy.float64]]],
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
            linear_rgb: Scene-linear RGB of a spectrum at tones.

        Returns:
            Estimated plane with replicate error, or image, color, and node evaluation faults. The image aliases the unchanged input when the population cannot contribute.
        """
        held = self.clock.held(frame)
        opening, closing = shutter if self.motion_blur else (0.0, 0.0)
        scintillation_time = self.scintillation.clock(frame, rate) if self.emission is not None and self.twinkle > 0.0 else 0.0
        channel = numpy.array(fringed(numpy.asarray(self.fringe), numpy))
        config_id = spectrum_config(linear_rgb)

        def scatter_planes(shape: tuple[int, int]) -> Outcome[NDArray[numpy.float64]]:
            height, width = shape
            dx, dy = (bounds.right - bounds.left) / width, (bounds.top - bounds.bottom) / height

            def baked(
                reach: float,
                keys: NDArray[numpy.int64],
                scales: NDArray[numpy.float64],
                rest_centers: NDArray[numpy.float64],
                radii: NDArray[numpy.float64],
                gains: NDArray[numpy.float64],
                coating: NDArray[numpy.float64],
                light: NDArray[numpy.float64],
                thermal: NDArray[numpy.float64],
            ) -> Outcome[NDArray[numpy.float64]]:
                count = len(keys)
                optical = radii + self.defocus * numpy.abs(scales - self.focal)
                speed, heading = self.clock.speed / rate, self.heading
                centers = rest_centers + held * heading * speed * scales[:, None]
                sway = self.turbulence * scales * reach
                extent = optical * max(1.0, 1.0 / self.squeeze) + scales * (speed * max(abs(opening), abs(closing))) + 2.0**0.5 * sway
                tree = cKDTree(centers)
                largest_extent = extent.max(initial=0.0)
                illuminant = light * (1.0 - self.incandescence + self.incandescence * thermal)
                radiance = exp2(self.emission.intensity) if self.emission is not None else 0.0
                unit_area, _ = self.iris.integral(self.population.softness, epsabs=precision.absolute, epsrel=precision.relative) if count and self.emission is not None else (1.0, 0.0)
                weight = pi * optical**2 / self.squeeze / (dx * dy)

                @cache
                def neighbors(index: numpy.intp) -> NDArray[numpy.intp]:
                    near = numpy.asarray(tree.query_ball_point(centers[index], extent[index] + largest_extent, return_sorted=True), dtype=numpy.intp)
                    return numpy.extract((near < index) & (numpy.linalg.norm(centers[near] - centers[index], axis=-1) <= extent[near] + extent[index]), near)

                def moved(selected: NDArray[numpy.intp], times: NDArray[numpy.float64]) -> Outcome[NDArray[numpy.float64]]:
                    rest: NDArray[numpy.float64] = rest_centers[selected] + times[:, None] * heading * speed * scales[selected, None]
                    return (
                        sampled(
                            identity,
                            {"position": numpy.column_stack((rest / scales[selected, None], numpy.zeros(len(selected)))), "w": self.evolution * times / rate},
                            *(drawn(self.wind, POSITION, W, origin(float(self.seed), float(stream(Particles.wind, axis))), NOTHING)[0] for axis in range(2)),
                        )
                        .map(lambda fields: numpy.stack(fields, axis=-1, dtype=numpy.float64))
                        .filter_with(lambda fields: bool(numpy.isfinite(fields).all()), partial(Fault.of, Reason.OUTSIDE, item_key(type(self), Particles.wind), member="finite density"))
                        .map(lambda fields: rest - (bounds.left, bounds.bottom) + self.turbulence * scales[selected, None] * (2.0 * fields - 1.0))
                        if self.turbulence != 0.0 and len(selected)
                        else Ok(rest - (bounds.left, bounds.bottom))
                    )

                def profiles(selected: NDArray[numpy.intp], offsets: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
                    scaled = (offsets * (self.squeeze, 1.0))[..., None, :] / (optical[selected, None, None, None] * numpy.where(channel > 0.0, channel, 1.0)[:, None])
                    profile: NDArray[numpy.float64] = self.iris.profile(scaled[..., 0], scaled[..., 1], self.population.softness, numpy)
                    return numpy.where(channel > 0.0, profile, 0.0)

                def modulated(selected: NDArray[numpy.intp], times: NDArray[numpy.float64]) -> Outcome[NDArray[numpy.float64]]:
                    return (
                        sampled(
                            identity,
                            {"position": keys[selected].astype(numpy.float64), "w": scintillation_time + self.scintillation.speed / rate * (times - held)},
                            Noise(noise_dimensions="4D", scale=1.0, detail=0.0).node(POSITION, W),
                        ).map(lambda fields: 1.0 - self.twinkle * fields[0].astype(numpy.float64))
                        if self.emission is not None and self.twinkle > 0.0
                        else Ok(numpy.ones(len(times), dtype=numpy.float64))
                    )

                def deposited(observation: NDArray[numpy.float64], replicate: int) -> Outcome[None]:
                    net = (precision.points(3, replicate)[None] + uniforms(keys, stream(Precision, replicate), 3, seed=precision.seed)[:, None, :]) % 1.0
                    samples = net.shape[1]
                    times = held + opening + (closing - opening) * net[..., 2]
                    radius, angle = optical[:, None] * numpy.sqrt(net[..., 0]), tau * net[..., 1]
                    offsets = numpy.stack((radius * numpy.cos(angle) / self.squeeze, radius * numpy.sin(angle)), axis=-1)

                    def placed(rest: NDArray[numpy.float64]) -> Outcome[None]:
                        positions = rest.reshape(count, samples, 2) + offsets
                        inside = (positions[..., 0] >= 0.0) & (positions[..., 0] < width * dx) & (positions[..., 1] >= 0.0) & (positions[..., 1] < height * dy)
                        active = numpy.flatnonzero(inside.any(axis=1))
                        kept = [times[index][inside[index]] for index in active]
                        sizes = [len(held_times) for held_times in kept]
                        nearer = [neighbors(index) for index in active]
                        pairs = [len(near) * size for near, size in zip(nearer, sizes)]

                        def scatter(occluders: list[NDArray[numpy.float64]], twinkles: list[NDArray[numpy.float64]], entry: tuple[int, numpy.intp]) -> None:
                            slot, index = entry
                            selected, arrived, near = inside[index], positions[index][inside[index]], nearer[slot]
                            columns = numpy.floor(arrived[:, 0] / dx).astype(numpy.intp)
                            rows = height - 1 - numpy.floor(arrived[:, 1] / dy).astype(numpy.intp)
                            profile = profiles(numpy.array((index,)), offsets[index][None, selected])[0]
                            temporal = (1.0 - self.fade + self.fade * net[index, selected, 2]) / (1.0 - self.fade / 2.0) if opening != closing else numpy.ones(len(arrived), dtype=numpy.float64)
                            occluded = occluders[slot].reshape(len(near), len(kept[slot]), 2)
                            transmittance = transmitted(gains[near], numpy.mean(profiles(near, arrived[None] - occluded), axis=-1))
                            covered = gains[index] * numpy.mean(profile, axis=-1)[:, None] * numpy.append(coating[index], 1.0) if self.coverage is not None else 0.0
                            glowing = (
                                numpy.pad(
                                    profile
                                    * numpy.divide(
                                        radiance * gains[index] * pi * radii[index] ** 2 * illuminant[index],
                                        unit_area * numpy.square(optical[index] * channel) / self.squeeze,
                                        out=numpy.zeros(3, dtype=numpy.float64),
                                        where=channel > 0.0,
                                    )
                                    * twinkles[slot][:, None],
                                    ((0, 0), (0, 1)),
                                )
                                if self.emission is not None
                                else 0.0
                            )
                            numpy.add.at(observation, (rows, columns), (covered + glowing) * (weight[index] / samples * temporal * transmittance)[:, None])

                        def spread(occluding: NDArray[numpy.float64], twinkling: NDArray[numpy.float64]) -> None:
                            seq.iter(partial(scatter, numpy.split(occluding, numpy.cumsum(pairs)[:-1]), numpy.split(twinkling, numpy.cumsum(sizes)[:-1])))(enumerate(active))

                        return (
                            combined(
                                spread,
                                moved(numpy.concatenate(list(map(numpy.repeat, nearer, sizes))), numpy.concatenate([numpy.tile(held_times, len(near)) for near, held_times in zip(nearer, kept)])),
                                modulated(numpy.repeat(active, sizes), numpy.concatenate(kept)),
                            )
                            if len(active)
                            else Ok(None)
                        )

                    return moved(numpy.repeat(numpy.arange(count), samples), times.reshape(-1)).bind(placed)

                planes = numpy.zeros((precision.replicates, height, width, 4), dtype=numpy.float64)
                return accumulated(deposited(planes[replicate], replicate) for replicate in range(precision.replicates)).map(lambda _: planes)

            def evaluated(reach: float) -> Outcome[NDArray[numpy.float64]]:
                keys, scales, rest_centers, radii, gains, tones = self.layered(bounds, held, (opening, closing), reach, rate)
                count = len(keys)
                zeros, ones = numpy.zeros((count, 3), dtype=numpy.float64), numpy.ones((count, 3), dtype=numpy.float64)
                colors = accumulated((
                    linear_rgb(self.coverage, tones) if count and self.coverage is not None else Ok(zeros),
                    linear_rgb(self.emission.spectrum, tones) if count and self.emission is not None else Ok(zeros),
                    linear_rgb(self.temperature, tones) if count and self.emission is not None and self.incandescence > 0.0 else Ok(ones),
                ))

                def resolved(parts: tuple[NDArray[numpy.float64], ...]) -> Outcome[NDArray[numpy.float64]]:
                    coating, light, thermal = parts
                    match config_id:
                        case str():
                            return baked(reach, keys, scales, rest_centers, radii, gains, coating, light, thermal)
                        case None:
                            key = content_hash(
                                Particles, self, bounds, shape, held, rate, (opening, closing), scintillation_time, precision, arrays=(coating, light, thermal), providers=(numpy, scipy)
                            )
                            return cached_scatter(identity, key, lambda: baked(reach, keys, scales, rest_centers, radii, gains, coating, light, thermal))

                return colors.bind(resolved)

            match config_id:
                case str(cached_config):
                    key = content_hash(Particles, self, bounds, shape, held, rate, (opening, closing), scintillation_time, precision, cached_config, providers=(numpy, scipy, PyOpenColorIO))
                    return cached_scatter(identity, key, lambda: self.reach.bind(evaluated))
                case None:
                    return self.reach.bind(evaluated)

        def composited(source: NDArray[numpy.float64]) -> Outcome[Estimate[OpenImageIO.ImageBuf]]:
            def applied_planes(planes: NDArray[numpy.float64]) -> Outcome[Estimate[OpenImageIO.ImageBuf]]:
                observations = source[None] * (1.0 - planes[..., 3:4]) + planes
                estimate = Estimate.of(observations, precision)

                def held_image(image: OpenImageIO.ImageBuf) -> Estimate[OpenImageIO.ImageBuf]:
                    return estimate.holding(image)

                return located(estimate.value.astype(numpy.float32), plane).map(held_image)

            return scatter_planes((source.shape[0], source.shape[1])).bind(applied_planes)

        return (
            pixels(plane).map(lambda values: values.astype(numpy.float64)).bind(composited)
            if self.shown
            else pixels(plane).map(lambda values: Estimate.of(numpy.broadcast_to(values.astype(numpy.float64), (precision.replicates, *values.shape)), precision).holding(plane))
        )

    # --- [RENDERING]

    requested = staticmethod(precise)

    @property
    @override
    def prepared(self) -> Callable[[Stage], Outcome[Option[Prepared]]]:
        """Integrates particle light over the captured window and the scene shutter."""

        def prepared(stage: Stage) -> Outcome[Option[Prepared]]:
            timing = Shutter.of(stage.scene)
            covered = toggled(stage.values, lambda: colored(stage.values, self.coverage or Tint(), COVERAGE), COVERAGE)
            light = self.emission or Emission()
            lit = toggled(
                stage.values,
                lambda: colored(stage.values, light.spectrum, EMISSION, SPECTRUM).bind(lambda held: decoded(msgspec.structs.replace(light, spectrum=held), stage.values, EMISSION.key)),
                EMISSION,
            )

            def assembled(record: Particles, coverage: Option[Spectrum], light: Option[Emission], wind: Basis) -> Particles:
                return msgspec.structs.replace(record, coverage=coverage.to_optional(), emission=light.to_optional(), wind=wind)

            return (
                combined(assembled, decoded(self, stage.values), covered, lit, based(stage.values, self.wind, WIND))
                .bind(
                    lambda particles: particles.applied(
                        stage.identity,
                        stage.image,
                        stage.rasters[0].bounds,
                        frame=stage.scene.frame_current_final,
                        rate=rate(stage.scene),
                        shutter=(timing.opening * timing.length, (timing.opening + 1.0) * timing.length),
                        precision=stage.precision,
                        linear_rgb=partial(spectrum, stage.identity, config=stage.config),
                    )
                )
                .map(Some)
            )

        return prepared


# --- [OPERATIONS] -----------------------------------------------------------------------


def swing(values: ArrayLike) -> float:
    """Largest distance of cut values from the cut's middle, as a share of half the cut's range."""
    return float(numpy.abs(2.0 * numpy.asarray(values, dtype=numpy.float64) - 1.0).max())


def spectrum_config(linear_rgb: Callable[[Spectrum, NDArray[numpy.float64]], Outcome[NDArray[numpy.float64]]]) -> str | None:
    """Returns the OCIO cache id when `linear_rgb` evaluates `spectrum` under a concrete config."""
    match linear_rgb:
        case partial(func=func, keywords={"config": PyOpenColorIO.Config() as config}) if func is spectrum:
            return config.getCacheID()
        case _:
            return None


def store_scatter(cache_map: OrderedDict[ContentHash, NDArray[numpy.float64]], key: ContentHash, plane: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
    """Stores a read-only baked scatter plane in the bounded content-hash cache."""
    plane.setflags(write=False)
    match plane.nbytes <= SCATTER_CACHE_BYTES:
        case False:
            return plane
        case True:
            kept = tuple(
                item
                for item, total in zip(reversed(cache_map.items()), islice(accumulate((entry.nbytes for entry in reversed(cache_map.values())), initial=plane.nbytes), 1, None))
                if total <= SCATTER_CACHE_BYTES
            )[: SCATTER_CACHE_ENTRIES - 1]
            cache_map.clear()
            cache_map.update(reversed(kept))
            cache_map[key] = plane
            return plane


def cached_scatter(identity: Identity, key: ContentHash, build: Callable[[], Outcome[NDArray[numpy.float64]]]) -> Outcome[NDArray[numpy.float64]]:
    """Returns the cached baked scatter plane for `key`, building and storing it on a miss."""
    match SCATTER_CACHE.get(identity):
        case Some(cache_map):
            match cache_map.get(key):
                case None:
                    return build().map(partial(store_scatter, cache_map, key))
                case hit:
                    cache_map.move_to_end(key)
                    return Ok(hit)
        case _:
            return build()


# --- [INTERFACES] -----------------------------------------------------------------------

DEFAULTS: Final = Particles()
POPULATION: Final = InterfacePanel.of(item_key(Particles.population), DEFAULTS.population, description="Particle layout, size, and edge")
COVERAGE: Final = spectra(item_key(Particles.coverage), Tint(), "Scene-linear cover color by particle tone", Some(True))
EMISSION: Final = emission(item_key(Particles.emission), Emission(), "Light a particle adds", Some(False))
WIND: Final = bases(item_key(Particles.wind), DEFAULTS.wind, "Texture displacing each axis independently")

# --- [COMPOSITION] ----------------------------------------------------------------------

particles: Final = CompositorEffect(
    record=Particles,
    interface=Interface(
        inputs=fielded(DEFAULTS).inputs,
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
    registers=(SCATTER_CACHE,),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Particles", "particles"]
