"""Materials sent to MaterialX documents and USD stages, and opened again as nodes."""

from collections.abc import Iterator, Mapping
from functools import partial
from pathlib import Path
from typing import Final

import bpy
import numpy
from numpy.typing import NDArray
import pytest

from rasm.addons.addon import Addon
from rasm.blend_files.interchange.files import export_collection, import_file
from rasm.blender_host.scenes import emission_plane
from rasm.datablocks.rna.writes import write
from rasm.materials.interchange.materials import import_materialx, write_materialx
from rasm.materials.interchange.stages import export_hook, import_hook
from rasm.nodes.trees.editing import tree_of
from rasm.nodes.trees.links import links_of
from rasm.testing.outcomes import settled

# --- [VALUES] ---------------------------------------------------------------------------

AUTHORED: Final[Mapping[type[bpy.types.Node], Mapping[str, float | tuple[float, ...]]]] = {
    bpy.types.ShaderNodeTexNoise: {'inputs["Scale"].default_value': 7.0, 'inputs["Detail"].default_value': 3.0},
    bpy.types.ShaderNodeValToRGB: {"color_ramp.elements[0].color": (0.1, 0.2, 0.4, 1.0)},
    bpy.types.ShaderNodeBsdfPrincipled: {'inputs["Metallic"].default_value': 1.0, 'inputs["Anisotropic"].default_value': 0.5, 'inputs["Transmission Weight"].default_value': 0.5},
    bpy.types.ShaderNodeBump: {'inputs["Distance"].default_value': 0.01},
}

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def worn(scene: bpy.types.Scene) -> tuple[bpy.types.Object, bpy.types.Material]:
    """Link a square on one UV map, in a material colored by a ramp over noise, with brushed gloss and relief."""
    receiver, _ = emission_plane(scene, size=2.0, name="Receiver")
    mesh, material = receiver.data, receiver.active_material
    assert isinstance(mesh, bpy.types.Mesh)
    assert material is not None
    mesh.uv_layers.new(name="Chart")
    tree = settled(tree_of(material))
    tree.nodes.clear()
    noise, ramp, shader, relief, place, output = (tree.nodes.new(kind.__name__) for kind in (*AUTHORED, bpy.types.ShaderNodeTexCoord, bpy.types.ShaderNodeOutputMaterial))
    for node, values in zip((noise, ramp, shader, relief), AUTHORED.values(), strict=True):
        settled(write(node, values))
    for source, target in (
        (place.outputs["Object"], noise.inputs["Vector"]),
        (noise.outputs[0], ramp.inputs[0]),
        (ramp.outputs["Color"], shader.inputs["Base Color"]),
        (noise.outputs[0], relief.inputs["Height"]),
        (relief.outputs["Normal"], shader.inputs["Normal"]),
        (shader.outputs[0], output.inputs["Surface"]),
    ):
        tree.links.new(source, target)
    return receiver, material


# --- [OPERATIONS] -----------------------------------------------------------------------


def lanes(node: bpy.types.Node, path: str) -> NDArray[numpy.float64]:
    """Read a member of a node by its data path."""
    return numpy.ravel(numpy.asarray(node.path_resolve(path), numpy.float64))


def assert_as_authored(material: bpy.types.Material) -> None:
    """Find every value a person set on the nodes behind a surface, whose color and normal are still linked."""
    tree = settled(tree_of(material))
    for kind, values in AUTHORED.items():
        node = next(node for node in tree.nodes if isinstance(node, kind))
        for path, value in values.items():
            numpy.testing.assert_allclose(lanes(node, path), numpy.ravel(value), atol=5e-5, err_msg=f"{kind.__name__}.{path}")
    linked = {link.to_socket.name for link in tree.links if isinstance(link.to_node, bpy.types.ShaderNodeBsdfPrincipled) and link.to_socket is not None}
    assert linked - {"Tangent"} == {"Base Color", "Normal"}


def lobes(socket: bpy.types.NodeSocket, area: float = 1.0) -> Iterator[tuple[str, NDArray[numpy.float64]]]:
    """Follow a surface through the shaders it mixes and adds, and yield what each closure lets through or gives off over its area."""
    for node in (link.from_node for link in links_of(socket) if link.from_node is not None):
        inputs = node.inputs
        match node:
            case bpy.types.ShaderNodeMixShader():
                share = lanes(node, "inputs[0].default_value").item()
                yield from (*lobes(inputs[1], area * (1.0 - share)), *lobes(inputs[2], area * share))
            case bpy.types.ShaderNodeAddShader():
                yield from (*lobes(inputs[0], area), *lobes(inputs[1], area))
            case _:
                strength = lanes(node, 'inputs["Strength"].default_value') if "Strength" in inputs else 1.0
                yield node.bl_idname, area * strength * lanes(node, 'inputs["Color"].default_value')[:3]


# --- [TESTS] ----------------------------------------------------------------------------


def test_materialx_document_returns_the_nodes_a_person_set(worn: tuple[bpy.types.Object, bpy.types.Material], addon: Addon, tmp_path: Path) -> None:
    """Noise, a ramp, relief and brushed gloss come back with their settings, on the object that opened them."""
    (receiver, material), path = worn, tmp_path / "wall.mtlx"
    settled(write_materialx(bpy.context, material, path, receiver))
    opened = settled(import_materialx(bpy.context, path, addon.manifest.id, receiver))
    assert (receiver.active_material, opened.losses) == (opened.material, ())
    assert_as_authored(opened.material)


@pytest.mark.usefixtures("worn")
def test_usd_stage_returns_the_nodes_a_person_set(scene: bpy.types.Scene, addon: Addon, tmp_path: Path) -> None:
    """The same nodes come back from a stage that also holds a Preview Surface, with the losses it was written with."""
    path, options = tmp_path / "wall.usda", {"export_materials": True, "generate_preview_surface": True, "generate_materialx_network": True, "rename_uvmaps": False}
    exported = settled(export_collection(bpy.ops.wm.usd_export, scene.collection, path, hook=export_hook, **options))
    imported = settled(import_file(bpy.ops.wm.usd_import, path, hook=partial(import_hook, addon)))
    (material,) = (block for block in imported.blocks if isinstance(block, bpy.types.Material))
    (told,), (returned,) = exported.translated.values(), imported.translated.values()
    assert imported.untranslated == {}
    assert_as_authored(material)
    assert "UsdPreviewSurface" in path.read_text(encoding="utf-8")
    assert {fault.member for fault in told} == {fault.member for fault in returned}


def test_an_unlit_surface_shares_its_light_between_emission_transmission_and_cutout(addon: Addon, tmp_path: Path) -> None:
    """Give off what is not transmitted, tint what is, and let everything through where the surface is cut out."""
    path = tmp_path / "unlit.mtlx"
    path.write_text(
        """<materialx version="1.39">
        <surface_unlit name="Glow" type="surfaceshader">
          <input name="emission" type="float" value="2"/><input name="emission_color" type="color3" value="0.2, 0.4, 0.8"/>
          <input name="transmission" type="float" value="0.25"/><input name="transmission_color" type="color3" value="0.3, 0.6, 0.9"/>
          <input name="opacity" type="float" value="0.7"/>
        </surface_unlit>
        <surfacematerial name="Panel" type="material"><input name="surfaceshader" type="surfaceshader" nodename="Glow"/></surfacematerial>
        </materialx>""",
        encoding="utf-8",
    )
    output = settled(tree_of(settled(import_materialx(bpy.context, path, addon.manifest.id)).material)).get_output_node("ALL")
    assert output is not None
    found = {bpy.types.ShaderNodeEmission.__name__: numpy.zeros(3), bpy.types.ShaderNodeBsdfTransparent.__name__: numpy.zeros(3)}
    for kind, light in lobes(output.inputs["Surface"]):
        found[kind] += light
    given, passed = found.values()
    numpy.testing.assert_allclose(given, 0.7 * 0.75 * 2.0 * numpy.array((0.2, 0.4, 0.8)), rtol=1e-5)
    numpy.testing.assert_allclose(passed, 0.3 + 0.7 * 0.25 * numpy.array((0.3, 0.6, 0.9)), rtol=1e-5)
