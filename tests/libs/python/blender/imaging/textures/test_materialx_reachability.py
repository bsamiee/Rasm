"""Outputs of MaterialX node graphs that lead to each other."""

from MaterialX.PyMaterialXCore import createDocument
from MaterialX.PyMaterialXFormat import readFromXmlString
import pytest

from rasm.textures.errors import MaterialXError
from rasm.textures.materialx.documents import data_library
from rasm.textures.materialx.evaluation import graph_samples

# --- [TESTS] ----------------------------------------------------------------------------


def test_a_cycle_is_refused_and_spoils_no_output_beside_it() -> None:
    """Read both components of one vector through a second graph, before and after an output that leads back to itself."""
    document = createDocument()
    document.setDataLibrary(data_library())
    readFromXmlString(
        document,
        """<materialx version="1.39">
        <nodegraph name="Channels">
          <separate2 name="pair" type="multioutput"><input name="in" type="vector2" value="0.125, 0.625"/></separate2>
          <output name="outx" type="float" nodename="pair" output="outx"/>
          <output name="outy" type="float" nodename="pair" output="outy"/>
          <output name="cycle" type="float" nodegraph="Forward" output="return"/>
        </nodegraph>
        <nodegraph name="Forward">
          <output name="outx" type="float" nodegraph="Channels" output="outx"/>
          <output name="outy" type="float" nodegraph="Channels" output="outy"/>
          <output name="return" type="float" nodegraph="Channels" output="cycle"/>
        </nodegraph>
        </materialx>""",
    )
    graph = document.getNodeGraph("Forward")
    assert graph is not None
    read, (across, up, cycle) = graph_samples(graph, {}, "", lambda _image, at: at), graph.getOutputs()
    assert read(up).item() == 0.625
    with pytest.raises(MaterialXError, match="cyclic MaterialX connection"):
        read(cycle)
    assert (read(across).item(), read(up).item()) == (0.125, 0.625)
