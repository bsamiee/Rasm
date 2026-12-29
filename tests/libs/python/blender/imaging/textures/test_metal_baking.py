"""MaterialX image defaults and signed data channels on Metal."""

from pathlib import Path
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
def test_materialx_composes_signed_texture_and_unspecified_image_default_in_texture_space(tmp_path: Path) -> None:
    """Signed channels and connected image defaults survive a multipart Metal bake."""
    size, offset = (13, 7), (-0.7, 0.2)
    row, column = numpy.indices(size[::-1], numpy.float32)
    slopes = numpy.stack((column / 8 - 1.2, 1.6 - row / 3 - column / 16), axis=-1)
    field, defaults = (Pass(layer=name, channels=("X", "Y"), role=PassRole.DATA) for name in ("Slope", "Defaults"))
    source = settled(Multilayer.written(tmp_path / "cut.exr", ((field,),), Storage(), size, {}, lambda _: Ok(slopes)))
    graph = source.with_suffix(".mtlx")
    graph.write_text(
        f"""<materialx version="1.39"><nodegraph name="Cut">
        <image name="relief" type="vector2"><input name="file" type="filename" value="{source.name}"/></image>
        <image name="offset" type="vector2"><input name="default" type="vector2" value="{offset[0]}, {offset[1]}"/></image>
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
    delta = numpy.array(offset, numpy.float32)
    expected = {field: slopes + delta, defaults: numpy.broadcast_to(delta, slopes.shape)}
    assert {layer.name for layer in file.layers} == {item.layer for item in expected}
    for item, values in expected.items():
        numpy.testing.assert_allclose(settled(file.picked((item.layer,), item.channels)), values, atol=1e-6, err_msg=item.layer)
