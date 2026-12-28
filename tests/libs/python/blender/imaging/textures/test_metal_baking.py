"""MaterialX image defaults and signed data channels on Metal."""

import pathlib
import sys

from expression import Ok
import numpy
import pytest

from rasm.rasters.files.formats import Storage
from rasm.rasters.files.multilayer import Multilayer, Pass, PassRole
from rasm.testing.outcomes import settled

if sys.platform == "darwin":
    from rasm.textures.materialx.rendering import bake_outputs

# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.skipif(sys.platform != "darwin", reason="MaterialX Metal renderer")
@pytest.mark.timeout(30, method="thread")
def test_materialx_composes_signed_texture_and_unspecified_image_default_in_texture_space(tmp_path: pathlib.Path) -> None:
    """Signed channels and connected image defaults survive a multipart Metal bake."""
    size = 13, 7
    row, column = numpy.mgrid[: size[1], : size[0]].astype(numpy.float32)
    slopes = numpy.stack((column / 8 - 1.2, 1.6 - row / 3 - column / 16), axis=-1)
    field = Pass(layer="Slope", channels=("X", "Y"), role=PassRole.DATA)
    defaults = Pass(layer="Defaults", channels=("X", "Y"), role=PassRole.DATA)
    settled(Multilayer.written(tmp_path / "cut.exr", ((field,),), Storage(), size, {}, lambda _: Ok(slopes)))
    graph = tmp_path / "cut.mtlx"
    graph.write_text(
        """<materialx version="1.39"><nodegraph name="Cut">
        <image name="relief" type="vector2"><input name="file" type="filename" value="cut.exr"/></image>
        <image name="offset" type="vector2"><input name="default" type="vector2" value="-0.7, 0.2"/></image>
        <add name="shift" type="vector2">
          <input name="in1" type="vector2" nodename="relief"/>
          <input name="in2" type="vector2" nodename="offset"/>
        </add>
        <output name="slope" type="vector2" nodename="shift"/>
        <output name="defaults" type="vector2" nodename="offset"/>
        </nodegraph></materialx>""",
        encoding="utf-8",
    )
    file = settled(bake_outputs(graph, tmp_path / "result.exr", {field: "Cut/slope", defaults: "Cut/defaults"}, size=size).bind(Multilayer.read))
    assert {layer.name for layer in file.layers} == {field.layer, defaults.layer}
    offset = numpy.array((-0.7, 0.2), dtype=numpy.float32)
    numpy.testing.assert_allclose(settled(file.picked((field.layer,), field.channels)), slopes + offset, atol=1e-6)
    numpy.testing.assert_allclose(settled(file.picked((defaults.layer,), defaults.channels)), numpy.broadcast_to(offset, slopes.shape), atol=1e-6)
