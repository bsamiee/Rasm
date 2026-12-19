"""Native compositor graph inputs shared by the pixel cases."""

from collections.abc import Callable
from typing import override

import numpy
from numpy.typing import NDArray
import pytest

from rasm.blender.nodes.terms import Expr
from rasm.blender.render.compositor.effects import CompositorRecord, Mix
from rasm.blender.render.compositor.inputs import GraphInputs
from rasm.records.faults import Outcome


@pytest.fixture
def eval_graph(
    eval_effect: Callable[[CompositorRecord, NDArray[numpy.float32], Mix], NDArray[numpy.float32]],
) -> Callable[[Callable[[GraphInputs], Outcome[Expr]], NDArray[numpy.float32], Mix], NDArray[numpy.float32]]:
    """Evaluate an authored graph without declaring unrelated effect settings."""

    def evaluate(graph: Callable[[GraphInputs], Outcome[Expr]], plane: NDArray[numpy.float32], mix: Mix, /) -> NDArray[numpy.float32]:
        class GraphSample(CompositorRecord, frozen=True, kw_only=True):
            @override
            def graph(self, shell: GraphInputs) -> Outcome[Expr]:
                return graph(shell)

        return eval_effect(GraphSample(), plane, mix)

    return evaluate
