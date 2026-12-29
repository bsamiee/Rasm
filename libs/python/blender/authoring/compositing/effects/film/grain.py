"""Grain of photographic film, as a synthetic field or a scan."""

from functools import cache
from pathlib import Path
from typing import Annotated, Final, override

import bpy
from expression import Ok, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.compositing.color.transforms import space_item
from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, EffectScale, Mix
from rasm.compositing.effects.graphs import GraphInputs
from rasm.compositing.operations.filters import tiled
from rasm.compositing.operations.masks import luminance
from rasm.compositing.operations.motion import RandomPattern
from rasm.compositing.panels.fields import FilePath
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.image_data.generated import GeneratedImage
from rasm.image_data.images import read_image
from rasm.image_data.settings import ImageSettings
from rasm.nodes.expressions.values import clamp, Expr, Input, math, mix, vector_math
from rasm.nodes.settings.images import image_texture
from rasm.rasters.arithmetic import smoothstep
from rasm.rasters.color.processors import GRAY, Stops
from rasm.rasters.files.images import read_file
from rasm.rasters.sampling.noise import blue_noise_tile, correlated, normal_scores, stream
from rasm.records.faults import combined, Outcome
from rasm.records.fields import NonNegative, Positive, Unit
from rasm.records.hashes import content_hash, ContentHash

# --- [VALUES] ---------------------------------------------------------------------------

TILES: Final = Ownership(kind=bpy.types.Image, key="grain_tile", persistence=Persistence.USED)

# --- [TYPES] ----------------------------------------------------------------------------


class Tones(msgspec.Struct, frozen=True, kw_only=True):
    """Amount of grain in dark, middle and bright areas."""

    shadows: Annotated[Input[Unit], msgspec.Meta(description="Share of the grain in dark areas")] = 1.0
    midtones: Annotated[Input[Unit], msgspec.Meta(description="Share of the grain in middle tones")] = 1.0
    highlights: Annotated[Input[Unit], msgspec.Meta(description="Share of the grain in bright areas")] = 1.0
    dark: Annotated[Input[Stops], msgspec.Meta(description="Stops from middle gray below which an area counts as dark", extra={"usual": (-6.0, 0.0)})] = -2.0
    bright: Annotated[Input[Stops], msgspec.Meta(description="Stops from middle gray above which an area counts as bright", extra={"usual": (0.0, 6.0)})] = 2.0
    softness: Annotated[Input[Positive], msgspec.Meta(description="Stops the change from one range to the next takes", extra={"usual": (0.5, 4.0)})] = 2.0

    def share(self, level: Expr, /) -> Expr:
        """Share of the grain at a luminance."""
        stops = math("LOGARITHM", math("MAXIMUM", level, 1e-6) / GRAY, 2.0)

        def past(distance: Expr) -> Expr:
            return smoothstep(clamp(distance / self.softness + 0.5))

        toned = mix(past(math("SUBTRACT", self.dark, stops)), self.midtones, self.shadows)
        return mix(past(stops - self.bright), toned, self.highlights)


class FilmGrain(CompositorRecord, frozen=True, kw_only=True):
    """Adds the grain of film, which varies the density of the negative and so scales with the light."""

    strength: Annotated[Input[NonNegative], msgspec.Meta(description="Deviation of the density, 0.1 for about a tenth more or less light", extra={"usual": (0.0, 0.12)})] = 0.04
    width: Annotated[Input[Positive], msgspec.Meta(description="Grain diameter over greater frame side", extra={"usual": (0.0005, 0.003)})] = 0.00104
    color: Annotated[Input[Unit], msgspec.Meta(description="Grain of its own in each channel as in color film, none as in black and white")] = 0.0
    scan: Annotated[FilePath | None, msgspec.Meta(description="Scan of real grain to tile over the frame in place of the synthetic field")] = None
    scan_width: Annotated[Input[Positive], msgspec.Meta(description="Width of one scan over greater frame side")] = 1.0
    tones: Tones = Tones()
    pattern: RandomPattern = RandomPattern()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Multiplies light by a lognormal factor of mean 1, read from a tile of normal scores that moves with every new pattern.

        Returns:
            The picture with its grain. A pixel wider than a grain averages several, so there the grain is weaker.
        """
        phase = vector_math("FRACTION", self.pattern.offset(stream(FilmGrain)))
        own, shared = math("SQRT", self.color), math("SQRT", math("SUBTRACT", 1.0, self.color))

        def developed(field: tuple[NDArray[numpy.float32], GeneratedImage, Input[float]]) -> Expr:
            plane, image, extent = field
            place = vector_math("MULTIPLY_ADD", vector_math("SCALE", phase, extent), (1.0, 1.0, 0.0), inputs.space.point)
            density = math("DIVIDE", plane.shape[1], extent)
            scores = tiled(image_texture(image), place, density, correlated(plane))
            normal = vector_math("MULTIPLY_ADD", scores, own, scores["Alpha"] * shared)
            strength = math("MULTIPLY", self.strength, math("MAXIMUM", density / inputs.space.greater, 1.0) ** -fading(plane))
            return vector_math("POWER", (numpy.e,) * 3, vector_math("MULTIPLY_ADD", normal, strength, strength * strength * -0.5))

        config = inputs.context.config
        return combined(luminance(config, inputs.color), self.field(inputs).map(developed)).map(lambda level, factor: mix(self.tones.share(level), inputs.color, factor, blend="MULTIPLY"))

    def field(self, inputs: GraphInputs, /) -> Outcome[tuple[NDArray[numpy.float32], GeneratedImage, Input[float]]]:
        """Tile of normal scores, its image and the share of the frame it covers. A packed scan stays usable without its source file."""
        config, path = inputs.context.config, self.scan
        space = space_item(config, PyOpenColorIO.ROLE_DATA)
        settings = ImageSettings(colorspace=space.to_option().to_optional(), alpha_mode="CHANNEL_PACKED")
        if path is None:
            plane, key = synthetic_field()
            image = GeneratedImage(ownership=TILES, content=key, name="Film Grain", pixels=lambda: Ok(Some(plane)), settings=settings)
            return space.map(lambda _: (plane, image, math("MULTIPLY", self.width, plane.shape[1] / 2.0)))

        @cache
        def scanned() -> Outcome[NDArray[numpy.float32]]:
            return read_file(Path(bpy.path.abspath(path)), config, colorspace=PyOpenColorIO.ROLE_DATA).map(lambda file: scanned_field(file.pixels))

        tile = GeneratedImage(ownership=TILES, content=content_hash(FilmGrain, path.encode()), name=f"Film Grain {Path(path).name}", pixels=lambda: scanned().map(Some), settings=settings)
        packed = tile.identity.map(lambda identity: TILES.find(inputs.context.namespace, content=identity))
        scores = packed.bind(lambda found: found.map(lambda held: read_image(held, config).map(lambda file: file.pixels)).default_with(scanned))
        return combined(scores, space).map(lambda values, _: (values, tile, self.scan_width))


# --- [OPERATIONS] -----------------------------------------------------------------------


def scanned_field(plane: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
    """Normal scores of a scan, its channels beside their mean."""
    color = plane[..., (0, 1, 2) if plane.shape[2] >= 3 else (0, 0, 0)]
    return normal_scores(numpy.dstack((color, color.mean(axis=2, dtype=numpy.float64))))


def fading(plane: NDArray[numpy.float32], /) -> float:
    """Power by which the deviation of a tile falls with the side of the squares it is averaged over, read from squares of 4 by 4."""
    side = 4
    height, width = (extent // side for extent in plane.shape[:2])
    squares = plane[: height * side, : width * side].reshape(height, side, width, side, -1).mean(axis=(1, 3), dtype=numpy.float64)
    return float(numpy.log(plane.std(dtype=numpy.float64) / squares.std()) / numpy.log(side))


@cache
def synthetic_field() -> tuple[NDArray[numpy.float32], ContentHash]:
    """Seamless tile of four blue-noise channels as normal scores, with the key of its image."""
    tile = normal_scores(blue_noise_tile(4))
    return tile, content_hash(FilmGrain, arrays=(tile,))


# --- [COMPOSITION] ----------------------------------------------------------------------

film_grain: Final = CompositorEffect(
    FilmGrain, mix=Mix.STRAIGHT, scale=EffectScale.FINE, synonyms=("grain", "film", "texture", "analog", "35mm", "16mm", "super 8", "halide", "noise"), main=(FilmGrain.strength,), registers=(TILES,)
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FilmGrain", "film_grain"]
