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
from rasm.render.view_layers.passes import PassRequest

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

    requested = PassRequest(precise=True)

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Multiplies light by a lognormal factor of mean 1, read from a tile of normal scores that moves with every new pattern.

        Returns:
            The picture with its grain. A pixel wider than a grain averages several, so there the grain is weaker.
        """
        phase = vector_math("FRACTION", self.pattern.offset(stream(FilmGrain)))
        own, shared = math("SQRT", self.color), math("SQRT", math("SUBTRACT", 1.0, self.color))

        def developed(field: tuple[NDArray[numpy.float32], ContentHash, str, Input[float]], space: str) -> Expr:
            plane, key, name, extent = field
            image = image_texture(GeneratedImage(ownership=TILES, content=key, name=name, pixels=lambda: Ok(Some(plane)), settings=ImageSettings(colorspace=space, alpha_mode="CHANNEL_PACKED")))
            place = vector_math("MULTIPLY_ADD", vector_math("SCALE", phase, extent), (1.0, 1.0, 0.0), inputs.space.point)
            density = math("DIVIDE", plane.shape[1], extent)
            scores = tiled(image, place, density, correlated(plane))
            normal = vector_math("MULTIPLY_ADD", scores, own, scores["Alpha"] * shared)
            strength = math("MULTIPLY", self.strength, math("MAXIMUM", density / inputs.space.greater, 1.0) ** -fading(plane))
            return vector_math("POWER", (numpy.e,) * 3, vector_math("MULTIPLY_ADD", normal, strength, strength * strength * -0.5))

        return combined(luminance(inputs.context.config, inputs.color), combined(self.field(inputs), space_item(inputs.context.config, PyOpenColorIO.ROLE_DATA)).map(developed)).map(
            lambda level, factor: mix(self.tones.share(level), inputs.color, factor, blend="MULTIPLY")
        )

    def field(self, inputs: GraphInputs, /) -> Outcome[tuple[NDArray[numpy.float32], ContentHash, str, Input[float]]]:
        """Tile of normal scores with its key, its name and the share of the frame it covers."""
        match self.scan:
            case None:
                plane, key = synthetic_field()
                return Ok((plane, key, "Film Grain", math("MULTIPLY", self.width, plane.shape[1] / 2.0)))
            case path:
                key = content_hash(FilmGrain, path.encode())
                scores = (
                    TILES
                    .find(inputs.context.namespace, content=key)
                    .map(lambda image: read_image(image, inputs.context.config).map(lambda file: file.pixels))
                    .default_with(lambda: read_file(Path(bpy.path.abspath(path)), inputs.context.config, colorspace=PyOpenColorIO.ROLE_DATA).map(lambda file: scanned_field(file.pixels)))
                )
                return scores.map(lambda plane: (plane, key, f"Film Grain {Path(path).name}", self.scan_width))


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
