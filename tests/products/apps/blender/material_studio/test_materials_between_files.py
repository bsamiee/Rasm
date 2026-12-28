"""Materials given to a bare mesh by the commands of the installed extension, and handed on in files that open again."""

from pathlib import Path
from typing import Final

import bpy
import pytest

from rasm.addons.addon import Addon
from rasm.blender_host.plugin import Extension
from rasm.datablocks.operators import call_operator
from rasm.nodes.trees.editing import tree_of
from rasm.testing.outcomes import settled

# --- [VALUES] ---------------------------------------------------------------------------

LIMESTONE: Final = (0.62, 0.55, 0.43, 1.0)

# --- [OPERATIONS] -----------------------------------------------------------------------


def active_cube(scene: bpy.types.Scene) -> bpy.types.Object:
    """Adds a cube and makes it the only selected object."""
    assert bpy.ops.mesh.primitive_cube_add() == {"FINISHED"}
    cube = bpy.context.active_object
    assert cube is not None
    assert cube.name in scene.objects
    return cube


def painted(cube: bpy.types.Object, color: tuple[float, float, float, float]) -> bpy.types.Material:
    """Gives a bare mesh one plain material."""
    material = bpy.data.materials.new("Limestone")
    shader = next(node for node in settled(tree_of(material)).nodes if node.bl_idname == bpy.types.ShaderNodeBsdfPrincipled.__name__)
    base = shader.inputs["Base Color"]
    assert isinstance(base, bpy.types.NodeSocketColor)
    base.default_value = color
    assert isinstance(cube.data, bpy.types.Mesh)
    cube.data.materials.append(material)
    return material


def color_of(cube: bpy.types.Object) -> tuple[float, ...]:
    """Reads the color a cube wears, whichever node a file gave it."""
    material = cube.active_material
    assert material is not None
    (color,) = (
        socket.default_value
        for node in settled(tree_of(material)).nodes
        for socket in node.inputs
        if socket.name == "Base Color" and node.bl_idname.startswith("ShaderNodeBsdf") and not socket.is_linked
    )
    return tuple(color)


# --- [TESTS] ----------------------------------------------------------------------------


def test_a_material_leaves_as_materialx_and_opens_on_another_mesh(extension: Extension, addon: Addon, scene: bpy.types.Scene, tmp_path: Path) -> None:
    """The material of one object is written from the menus and given to a bare one, as nodes to edit."""
    commands, path = extension.module("rasm.materials.interchange.commands"), str(tmp_path / "limestone.mtlx")
    material = painted(active_cube(scene), LIMESTONE)
    assert settled(call_operator(addon.name(bpy.types.Operator, commands.export_materialx.key), {"filepath": path})) == {"FINISHED"}

    receiver = active_cube(scene)
    assert settled(call_operator(addon.name(bpy.types.Operator, commands.import_materialx.key), {"filepath": path})) == {"FINISHED"}
    assert receiver.active_material != material
    assert color_of(receiver) == pytest.approx(LIMESTONE, abs=1e-4)


def test_a_collection_leaves_as_usd_and_opens_with_editable_materials(extension: Extension, addon: Addon, scene: bpy.types.Scene, tmp_path: Path) -> None:
    """A stage written from the menus comes back as a new object whose shader still takes a color."""
    commands, path = extension.module("usd"), str(tmp_path / "limestone.usdc")
    painted(active_cube(scene), LIMESTONE)
    assert settled(call_operator(addon.name(bpy.types.Operator, commands.export_usd_collection.key), {"filepath": path, "extension": ".usdc"})) == {"FINISHED"}

    before = frozenset(scene.objects)
    assert settled(call_operator(addon.name(bpy.types.Operator, commands.import_usd.key), {"filepath": path})) == {"FINISHED"}
    (opened,) = (item for item in scene.objects if item not in before and isinstance(item.data, bpy.types.Mesh))
    assert color_of(opened) == pytest.approx(LIMESTONE, abs=1e-4)
