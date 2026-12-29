"""Base of the effects that read each pixel of the picture from another place."""

from abc import abstractmethod
from typing import override, Self

from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, DerivedInputs, Mix
from rasm.compositing.effects.graphs import GraphInputs
from rasm.compositing.operations.coordinates import WarpSampling
from rasm.nodes.expressions.values import Expr
from rasm.records.faults import Outcome

# --- [TYPES] ----------------------------------------------------------------------------


class Warp(CompositorRecord, frozen=True, kw_only=True):
    """Effect that moves the picture, each pixel read from a place the effect names."""

    sampling: WarpSampling = WarpSampling()

    @classmethod
    def effect(cls, *synonyms: str, category: str = "Transform", derives: tuple[DerivedInputs, ...] = ()) -> CompositorEffect[Self]:
        """Offers a warp with the coverage of the sampled picture and its scene inputs."""
        return CompositorEffect(cls, category=category, mix=Mix.RESULT, synonyms=synonyms, derives=derives)

    @abstractmethod
    def read_from(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Builds the frame fractions each pixel is read from, with their coverage in Z."""

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Reads the picture at every place."""
        return self.read_from(inputs).map(lambda place: self.sampling.read(inputs.color, place, inputs.space))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Warp"]
