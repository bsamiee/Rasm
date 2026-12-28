"""Materials sent to MaterialX documents and USD stages, and opened again as nodes."""

from functools import partial
from pathlib import Path

import bpy
import pytest

from rasm.addons.addon import Addon
from rasm.blend_files.interchange.files import export_collection, import_file
from rasm.blender_host.scenes import emission_plane
from rasm.materials.interchange.materials import import_materialx, write_materialx
from rasm.materials.interchange.stages import export_hook, import_hook
from rasm.nodes.trees.editing import tree_of
from rasm.testing.outcomes import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def patterned(material: bpy.types.Material) -> None:
    """Color a Principled surface by a ramp over noise, with brushed gloss and relief."""
    tree = settled(tree_of(material))
    tree.nodes.clear()
    kinds = (bpy.types.ShaderNodeOutputMaterial, bpy.types.ShaderNodeBsdfPrincipled, bpy.types.ShaderNodeValToRGB, bpy.types.ShaderNodeTexNoise, bpy.types.ShaderNodeTexCoord, bpy.types.ShaderNodeBump)
    output, shader, ramp, noise, place, relief = (tree.nodes.new(kind.__name__) for kind in kinds)
    noise.inputs["Scale"].default_value, noise.inputs["Detail"].default_value = 7.0, 3.0
    ramp.color_ramp.elements[0].color = (0.1, 0.2, 0.4, 1.0)
    shader.inputs["Metallic"].default_value, shader.inputs["Anisotropic"].default_value = 1.0, 0.5
    shader.inputs["Transmission Weight"].default_value, relief.inputs["Distance"].default_value = 0.5, 0.01
    for source, target in (
        (place.outputs["Object"], noise.inputs["Vector"]),
        (noise.outputs[0], ramp.inputs[0]),
        (ramp.outputs["Color"], shader.inputs["Base Color"]),
        (noise.outputs[0], relief.inputs["Height"]),
        (relief.outputs["Normal"], shader.inputs["Normal"]),
        (shader.outputs[0], output.inputs["Surface"]),
    ):
        tree.links.new(source, target)


def described(material: bpy.types.Material) -> dict[str, object]:
    """Read what a person set on the nodes behind a surface."""
    tree = settled(tree_of(material))
    noise, ramp, shader, relief = (
        next(node for node in tree.nodes if node.bl_idname == kind.__name__)
        for kind in (bpy.types.ShaderNodeTexNoise, bpy.types.ShaderNodeValToRGB, bpy.types.ShaderNodeBsdfPrincipled, bpy.types.ShaderNodeBump)
    )
    return {
        "scale": round(noise.inputs["Scale"].default_value, 4),
        "detail": round(noise.inputs["Detail"].default_value, 4),
        "color": tuple(round(lane, 4) for lane in ramp.color_ramp.elements[0].color),
        "metallic": round(shader.inputs["Metallic"].default_value, 4),
        "transmission": round(shader.inputs["Transmission Weight"].default_value, 4),
        "anisotropic": round(shader.inputs["Anisotropic"].default_value, 4),
        "distance": round(relief.inputs["Distance"].default_value, 4),
        "linked": {socket.name for socket in shader.inputs if socket.is_linked} - {"Tangent"},
    }


@pytest.fixture
def wearing(scene: bpy.types.Scene) -> bpy.types.Object:
    """Link a square that wears a patterned material on one UV map."""
    receiver, _ = emission_plane(scene, size=2.0, name="Receiver")
    receiver.data.uv_layers.new(name="Chart")
    patterned(receiver.active_material)
    return receiver


# --- [TESTS] ----------------------------------------------------------------------------


def test_materialx_document_returns_the_nodes_a_person_set(wearing: bpy.types.Object, addon: Addon, tmp_path: Path) -> None:
    """Noise, a ramp, relief and brushed gloss come back with their settings, on the object that opened them."""
    before, path = described(wearing.active_material), tmp_path / "wall.mtlx"
    settled(write_materialx(bpy.context, wearing.active_material, path, wearing))
    opened = settled(import_materialx(bpy.context, path, addon.manifest.id, wearing))

    assert wearing.active_material == opened.material
    assert opened.losses == ()
    assert described(opened.material) == before


def test_usd_stage_returns_the_nodes_a_person_set(wearing: bpy.types.Object, addon: Addon, tmp_path: Path) -> None:
    """The same nodes come back from a stage that also holds a Preview Surface, with the losses it was written with."""
    before, path, scene = described(wearing.active_material), tmp_path / "wall.usda", bpy.context.scene
    exported = settled(
        export_collection(bpy.ops.wm.usd_export, scene.collection, path, hook=export_hook, export_materials=True, generate_preview_surface=True, generate_materialx_network=True, rename_uvmaps=False)
    )
    imported = settled(import_file(bpy.ops.wm.usd_import, path, hook=partial(import_hook, addon)))
    (material,) = (block for block in imported.blocks if isinstance(block, bpy.types.Material))
    (told,), (returned,) = exported.translated.values(), imported.translated.values()

    assert imported.untranslated == {}
    assert described(material) == before
    assert "UsdPreviewSurface" in path.read_text(encoding="utf-8")
    assert {fault.member for fault in told} == {fault.member for fault in returned}


def test_materialx_unlit_import_preserves_emission_transmission_and_cutout(addon: Addon, tmp_path: Path) -> None:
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

    tree = settled(tree_of(settled(import_materialx(bpy.context, path, addon.manifest.id)).material))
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
