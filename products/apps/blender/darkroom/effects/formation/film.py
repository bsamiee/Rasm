"""Scene light exposed on a negative, printed and projected."""

from collections.abc import Mapping
from types import MappingProxyType
from typing import Final, override, Self

from expression import Ok
import msgspec
from rasm.nodes.expressions.values import Expr

from rasm.compositing.color.film import Characteristic, Dyes, Laboratory, Negative, Print, Printer
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.rasters.color.film import Film
from rasm.rasters.color.processors import REC709_SCENE
from rasm.records.faults import Outcome

# --- [VALUES] ---------------------------------------------------------------------------

BASE: Final = Film()
STOCKS: Final[Mapping[str, Film]] = MappingProxyType({
    "Film": BASE,
    "Film Nostalgia": msgspec.structs.replace(
        BASE,
        pre_exposure=5.563035,
        gains=(1.1, BASE.gains[1], 1.2),
        span=23.0 - BASE.low,
        negative=msgspec.structs.replace(BASE.negative, exposure=5.8),
        backlight=(0.99, 1.1, 1.035989),
        positive=msgspec.structs.replace(BASE.positive, density=40.0),
        black_point=-0.005,
        saturation=1.1,
    ),
    "Film Silver": msgspec.structs.replace(
        BASE,
        pre_exposure=3.9,
        pre_filter=(0.95, 0.975, 1.0),
        gains=(BASE.gains[0], BASE.gains[1], 1.06),
        negative=msgspec.structs.replace(BASE.negative, exposure=4.7, density=7.0),
        backlight=(0.9992, 0.99, 1.0),
        positive=msgspec.structs.replace(BASE.positive, exposure=4.7, density=30.0),
        black_point=0.0005,
        post_filter=(1.0, 1.0, 0.96),
        saturation=1.0,
    ),
})

# --- [TYPES] ----------------------------------------------------------------------------


class FilmStock(CompositorRecord, frozen=True, kw_only=True):
    """Exposes the scene on a negative, prints it and projects the print."""

    negative: Negative = Negative()
    printer: Printer = Printer()
    print: Print = Print()
    dyes: Dyes = Dyes()
    characteristic: Characteristic = Characteristic()

    @classmethod
    def of(cls, stock: Film, /) -> Outcome[Self]:
        """Controls that develop as a stock does."""
        return Laboratory.of(stock).map(lambda held: cls(negative=held.negative, printer=held.printer, print=held.print, dyes=held.dyes, characteristic=held.characteristic))

    @property
    @override
    def operation_space(self) -> str:
        return REC709_SCENE

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        return Ok(Laboratory(negative=self.negative, printer=self.printer, print=self.print, dyes=self.dyes, characteristic=self.characteristic).developed(inputs.color))


# --- [COMPOSITION] ----------------------------------------------------------------------

film_stock: Final = CompositorEffect(
    FilmStock, mix=Mix.STRAIGHT, pointwise=True, synonyms=("film", "flim", "print", "negative", "printer lights", "push", "pull", "nostalgia", "silver", "analog", "stock", "tonemap")
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["STOCKS", "FilmStock", "film_stock"]
