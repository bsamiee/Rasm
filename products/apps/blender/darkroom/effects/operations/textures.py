"""Procedural textures an artist chooses between."""

from enum import auto
from typing import Annotated

import msgspec
from rasm.nodes.expressions.conditions import menu_switches
from rasm.nodes.expressions.values import Expr, Input

from rasm.compositing.operations.motion import origin
from rasm.compositing.operations.procedural import drawn, Gabor, Magic, Perlin, Voronoi, Wave, White
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.nodes.interfaces.menus import MenuItem
from rasm.rasters.sampling.noise import Seed

# --- [TYPES] ----------------------------------------------------------------------------


class TextureKind(DescribedEnum):
    """Texture a pattern is drawn from."""

    PERLIN = auto(), "Soft shapes at several sizes, for smoke, clouds and fire"
    VORONOI = auto(), "Cells around scattered points"
    WAVE = auto(), "Bands or rings"
    GABOR = auto(), "Streaks lying along one direction"
    MAGIC = auto(), "Interlaced bright curves"
    WHITE = auto(), "Unrelated values on a grid of cells"


class TextureBasis(msgspec.Struct, frozen=True, kw_only=True):
    """Texture and the range of it that becomes density."""

    kind: Annotated[Input[TextureKind], msgspec.Meta(description="Texture the pattern is drawn from")] = TextureKind.PERLIN
    perlin: Perlin = Perlin()
    voronoi: Voronoi = Voronoi()
    wave: Wave = Wave()
    gabor: Gabor = Gabor()
    magic: Magic = Magic()
    white: White = White()

    def sampled(self, point: Expr, time: Input[float], seed: Input[Seed], /, *, stream: int, loss: Input[float] = 0.0) -> tuple[Expr, Expr]:
        """Reads one pattern of the texture, as density from 0 to 1 and the tone that colors it."""
        ((density, tone),) = self.patterns(point, time, seed, streams=(stream,), loss=loss)
        return density, tone

    def patterns(self, point: Expr, time: Input[float], seed: Input[Seed], /, *, streams: tuple[int, *tuple[int, ...]], loss: Input[float] = 0.0) -> tuple[tuple[Expr, Expr], ...]:
        """Reads several unrelated patterns of the texture at one point.

        Args:
            point: Position in the texture, over greater frame sides.
            time: How far the shapes have changed.
            seed: Number selecting the patterns.
            streams: One number for each pattern, apart from every other effect's under the same seed.
            loss: Amount taken from the texture before it becomes density.

        Returns:
            Density from 0 to 1 and tone of each pattern.
        """
        textures = dict(zip(TextureKind, (self.perlin, self.voronoi, self.wave, self.gabor, self.magic, self.white), strict=True))
        cases = {MenuItem.of(kind): tuple(part for stream in streams for part in drawn(texture, point, time, origin(seed, float(stream)), loss)) for kind, texture in textures.items()}
        columns = menu_switches(MenuItem.of(self.kind) if isinstance(self.kind, TextureKind) else self.kind, cases)
        return tuple(zip(columns[::2], columns[1::2], strict=True))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["TextureBasis", "TextureKind"]
