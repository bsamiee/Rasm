"""Procedural textures an artist chooses between."""

from enum import auto
from typing import Annotated

import msgspec

from rasm.compositing.operations.motion import origin
from rasm.compositing.operations.procedural import drawn, Gabor, Magic, Perlin, Voronoi, Wave, White
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.nodes.expressions.choices import menus
from rasm.nodes.expressions.terms import Expr, Input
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
        """Reads the texture at a point over greater frame sides.

        Args:
            point: Position in the texture.
            time: How far the shapes have changed.
            seed: Number selecting the pattern.
            stream: Pattern of one effect, apart from every other under the same seed.
            loss: Amount taken from the texture before it becomes density.

        Returns:
            Density from 0 to 1, and the tone that colors it.
        """
        cases = dict(zip(TextureKind, (self.perlin, self.voronoi, self.wave, self.gabor, self.magic, self.white), strict=True))
        density, tone = menus(self.kind, {MenuItem.of(kind): drawn(case, point, time, origin(seed, float(stream)), loss) for kind, case in cases.items()})
        return density, tone


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["TextureBasis", "TextureKind"]
