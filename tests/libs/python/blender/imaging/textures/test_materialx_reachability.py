"""Forwarded outputs in MaterialX node graphs."""

from collections.abc import Callable

from MaterialX.PyMaterialXCore import createDocument, Input, Node, NodeDef, Output, PortElement, Vector2
import pytest

from rasm.textures.errors import MaterialXError
from rasm.textures.materialx.documents import data_library
from rasm.textures.materialx.networks import graph_values

# --- [TESTS] ----------------------------------------------------------------------------


def test_cycle_does_not_alias_or_poison_forwarded_materialx_outputs() -> None:
    """A cycle in one branch leaves both components of a shared vector available in the others."""
    document = createDocument()
    library = data_library()
    document.setDataLibrary(library)
    definition = library.getNodeDef("ND_separate2_vector2")
    assert definition is not None
    source = definition.getActiveInput("in")
    assert source is not None
    graph = document.addNodeGraph("Channels")
    pair = graph.addNodeInstance(definition, "pair")
    pair.addInput(source.getName(), source.getType()).setValueString(str(Vector2(0.125, 0.625)))
    route = document.addNodeGraph("Forward")

    def forwarded(name: str) -> Output:
        port = definition.getActiveOutput(name)
        assert port is not None
        output = graph.addOutput(name, port.getType())
        output.setConnectedNode(pair)
        output.setOutputString(name)
        forwarded_output = route.addOutput(name, port.getType())
        forwarded_output.setConnectedOutput(output)
        return forwarded_output

    horizontal, vertical = forwarded("outx"), forwarded("outy")
    cycle = route.addOutput("return", vertical.getType())
    loop = graph.addOutput("cycle", vertical.getType())
    cycle.setConnectedOutput(loop)
    loop.setConnectedOutput(cycle)

    def separate(_node: Node, _definition: NodeDef, output: Output, value: Callable[[Input], object]) -> float:
        components = value(source)
        assert isinstance(components, Vector2)
        return components[{"outx": 0, "outy": 1}[output.getName()]]

    read = graph_values(route, separate, PortElement.getValue)
    assert read(vertical) == 0.625
    with pytest.raises(MaterialXError, match="cyclic MaterialX connection"):
        read(cycle)
    assert (read(horizontal), read(vertical)) == (0.125, 0.625)
