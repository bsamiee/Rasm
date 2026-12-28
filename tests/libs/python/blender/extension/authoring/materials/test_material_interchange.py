"""Materials sent to MaterialX documents and USD stages, and opened again as nodes."""

from collections.abc import Mapping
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
from rasm.testing.outcomes import settled

# --- [VALUES] ---------------------------------------------------------------------------

AUTHORED: Final[Mapping[type[bpy.types.Node], Mapping[str, float | tuple[float, ...]]]] = {
    bpy.types.ShaderNodeTexNoise: {'inputs["Scale"].default_value': 7.0, 'inputs["Detail"].default_value': 3.0},
    bpy.types.ShaderNodeValToRGB: {"color_ramp.elements[0].color": (0.1, 0.2, 0.4, 1.0)},
    bpy.types.ShaderNodeBsdfPrincipled: {'inputs["Metallic"].default_value': 1.0, 'inputs["Anisotropic"].default_value': 0.5, 'inputs["Transmission Weight"].default_value': 0.5},
    bpy.types.ShaderNodeBump: {'inputs["Distance"].default_value': 0.01},
}

# --- [OPERATIONS] -----------------------------------------------------------------------


def lanes(node: bpy.types.Node, path: str) -> NDArray[numpy.float64]:
    """Read a member of a node by its data path."""
    return numpy.ravel(numpy.asarray(node.path_resolve(path), numpy.float64))


def assert_as_authored(material: bpy.types.Material) -> None:
    """Find every value and label a person set on the nodes behind a surface, whose color and normal are still linked."""
    tree = settled(tree_of(material))
    for kind, values in AUTHORED.items():
        node = next(node for node in tree.nodes if isinstance(node, kind))
        assert node.label == kind.__name__
        for path, value in values.items():
            numpy.testing.assert_allclose(lanes(node, path), numpy.ravel(value), atol=5e-5, err_msg=f"{kind.__name__}.{path}")
    linked = {link.to_socket.name for link in tree.links if isinstance(link.to_node, bpy.types.ShaderNodeBsdfPrincipled) and link.to_socket is not None}
    assert linked - {"Tangent"} == {"Base Color", "Normal"}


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
        settled(write(node, {**values, "label": type(node).__name__}))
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
    path, operator = tmp_path / "wall.usda", bpy.ops.wm.usd_export
    exported = settled(
        export_collection(operator, scene.collection, path, hook=export_hook, export_materials=True, generate_preview_surface=True, generate_materialx_network=True, rename_uvmaps=False)
    )
    imported = settled(import_file(bpy.ops.wm.usd_import, path, hook=partial(import_hook, addon)))
    (material,) = (block for block in imported.blocks if isinstance(block, bpy.types.Material))
    (told,), (returned,) = exported.translated.values(), imported.translated.values()
    assert imported.untranslated == {}
    assert_as_authored(material)
    assert "UsdPreviewSurface" in path.read_text(encoding="utf-8")
    assert {fault.member for fault in told} == {fault.member for fault in returned}
