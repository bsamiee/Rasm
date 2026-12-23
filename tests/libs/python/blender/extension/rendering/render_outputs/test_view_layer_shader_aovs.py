"""Discover live shader AOVs within the requested view layer."""

from contextlib import ExitStack

import bpy
from expression import Some

from rasm.nodes.trees.editing import created, new_group
from rasm.render_outputs.view_layers.passes import synced
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_shader_aovs_respect_exclusion_and_restore_artist_passes_after_capture(scene: bpy.types.Scene) -> None:
    """Scope nested shader passes to visible materials and preserve existing AOVs."""
    foreground = bpy.data.collections.new("Foreground")
    scene.collection.children.link(foreground)
    material = bpy.data.materials.new("Ink")
    tree = material.node_tree
    assert isinstance(tree, bpy.types.ShaderNodeTree)

    shader_group = settled(new_group(bpy.types.ShaderNodeTree, "Print passes"))
    aov = settled(created(shader_group, bpy.types.ShaderNodeOutputAOV))
    assert aov.inputs is not None
    aov.aov_name = "Ink"
    rgb = shader_group.nodes.new(bpy.types.ShaderNodeRGB.__name__)
    shader_group.links.new(rgb.outputs[0], aov.inputs["Color"])
    shader_group.nodes.new(bpy.types.ShaderNodeOutputAOV.__name__)
    group = settled(created(tree, bpy.types.ShaderNodeGroup))
    group.node_tree = shader_group

    mesh = bpy.data.meshes.new("Panel")
    mesh.materials.append(material)
    foreground.objects.link(bpy.data.objects.new("Panel", mesh))
    visible = scene.view_layers[0]
    excluded = scene.view_layers.new("Background")
    excluded.layer_collection.children[foreground.name].exclude = True
    artist_pass = visible.aovs.add()
    artist_pass.name, artist_pass.type = "Ink", "VALUE"

    with ExitStack() as scope:
        settled(synced(scene, scope=Some(scope)))
        assert tuple((aov.name, aov.type) for aov in visible.aovs) == (("Ink", "COLOR"),)
        assert visible.aovs["Ink"] == artist_pass
        assert not tuple(excluded.aovs)

    assert tuple((aov.name, aov.type) for aov in visible.aovs) == (("Ink", "VALUE"),)
