"""Editable MaterialX unlit surfaces."""

from pathlib import Path

import bpy
import pytest

from rasm.addons.lifecycle.identity import Identity
from rasm.materials.exchange.imports.materials import import_material
from rasm.nodes.trees.editing import tree_of
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_materialx_unlit_import_preserves_emission_transmission_and_cutout(identity: Identity, tmp_path: Path) -> None:
    """Preserve distinct cutout, emission, and transmission in an imported surface."""
    path = tmp_path / "unlit.mtlx"
    path.write_text(
        """<materialx version="1.39">
  <surface_unlit name="Glow" type="surfaceshader">
    <input name="emission" type="float" value="2"/>
    <input name="emission_color" type="color3" value="0.2, 0.4, 0.8"/>
    <input name="transmission" type="float" value="0.25"/>
    <input name="transmission_color" type="color3" value="0.3, 0.6, 0.9"/>
    <input name="opacity" type="float" value="0.7"/>
  </surface_unlit>
  <surfacematerial name="Panel" type="material">
    <input name="surfaceshader" type="surfaceshader" nodename="Glow"/>
  </surfacematerial>
</materialx>""",
        encoding="utf-8",
    )

    tree = settled(tree_of(settled(import_material(path, identity.manifest.id))))
    output = tree.get_output_node("ALL")
    assert output is not None
    producers = {link.to_socket: link.from_node for link in tree.links}
    surface = producers[output.inputs["Surface"]]
    assert isinstance(surface, bpy.types.ShaderNodeMixShader)
    assert surface.inputs is not None
    assert surface.inputs[0].default_value == pytest.approx(0.7)
    cutout, lit = (producers[surface.inputs[index]] for index in (1, 2))
    assert isinstance(cutout, bpy.types.ShaderNodeBsdfTransparent)
    assert cutout.inputs is not None
    assert tuple(cutout.inputs["Color"].default_value) == pytest.approx((1.0, 1.0, 1.0, 1.0))
    assert isinstance(lit, bpy.types.ShaderNodeAddShader)
    assert lit.inputs is not None
    components = tuple(producers[socket] for socket in lit.inputs)
    assert len(components) == 2
    (emission,) = (node for node in components if isinstance(node, bpy.types.ShaderNodeEmission))
    (transmission,) = (node for node in components if isinstance(node, bpy.types.ShaderNodeBsdfTransparent))
    assert emission.inputs is not None
    assert transmission.inputs is not None
    assert tuple(emission.inputs["Color"].default_value) == pytest.approx((0.2, 0.4, 0.8, 1.0))
    assert emission.inputs["Strength"].default_value == pytest.approx(1.5)
    assert tuple(transmission.inputs["Color"].default_value) == pytest.approx((0.075, 0.15, 0.225, 1.0))
