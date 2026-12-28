"""Split, name and draw the view layers of a scene, and add the shader passes their materials write."""

from contextlib import ExitStack

import bpy

from rasm.render.view_layers.collections import split_layers
from rasm.render.view_layers.freestyle import Freestyle
from rasm.render.view_layers.passes import add_used_passes
from rasm.render.view_layers.selection import rename_layers
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_each_collection_gets_one_layer_where_the_others_only_light_it(scene: bpy.types.Scene) -> None:
    """Split three collections into layers, and add none for them a second time."""
    names = ("Hero", "Props", "Env")
    for name in names:
        scene.collection.children.link(bpy.data.collections.new(name))

    layers = settled(split_layers(scene))

    indirect = {(layer.name, child.name): child.indirect_only for layer in layers for child in layer.layer_collection.children}
    assert indirect == {(layer, child): layer != child for layer in names for child in names}
    assert settled(split_layers(scene)) == ()


def test_layers_trade_names_that_others_hold(scene: bpy.types.Scene) -> None:
    """Number three layers by their place in the list, where each wanted name belongs to another of them."""
    first = scene.view_layers[0]
    first.name = "02_Shot"
    layers = first, scene.view_layers.new("03_Shot"), scene.view_layers.new("01_Shot")

    assert settled(rename_layers(scene, "{order:2}_{layer}")) == 3
    assert [layer.name for layer in layers] == ["01_Shot", "02_Shot", "03_Shot"]
    assert settled(rename_layers(scene, "{order:2}_{layer}")) == 0


def test_a_layer_takes_the_lines_of_another_in_styles_of_its_own(scene: bpy.types.Scene) -> None:
    """Replace the line sets a layer had with those of another, and leave the first one's as they are once the copy is edited."""
    source, target = scene.view_layers[0], scene.view_layers.new("Target")
    target.freestyle_settings.linesets.new("Stale")
    source.freestyle_settings.crease_angle = 1.25
    outline = source.freestyle_settings.linesets.new("Outline")
    outline.select_border = False
    outline.linestyle.thickness = 4.5
    outline.linestyle.color_modifiers.new(name="DepthTint", type="DISTANCE_FROM_CAMERA")
    drawn = settled(Freestyle.read(source))

    settled(drawn.write(target, "studio"))

    assert settled(Freestyle.read(target)) == drawn
    target.freestyle_settings.linesets["Outline"].linestyle.thickness = 2.0
    assert outline.linestyle.thickness == 4.5


def test_shader_passes_reach_the_layers_that_show_their_material_and_go_again(scene: bpy.types.Scene) -> None:
    """Turn an artist's value pass into the color pass a nested group writes under its name, and add nothing to a layer without the material."""
    foreground = bpy.data.collections.new("Foreground")
    scene.collection.children.link(foreground)
    group = bpy.data.node_groups.new("Print passes", "ShaderNodeTree")
    assert isinstance(group, bpy.types.ShaderNodeTree)
    color, output = (group.nodes.new(kind.__name__) for kind in (bpy.types.ShaderNodeRGB, bpy.types.ShaderNodeOutputAOV))
    assert isinstance(output, bpy.types.ShaderNodeOutputAOV)
    assert output.inputs is not None
    output.aov_name = "Ink"
    group.links.new(color.outputs[0], output.inputs["Color"])
    group.nodes.new(bpy.types.ShaderNodeOutputAOV.__name__)
    material = bpy.data.materials.new("Ink")
    assert material.node_tree is not None
    nested = material.node_tree.nodes.new(bpy.types.ShaderNodeGroup.__name__)
    assert isinstance(nested, bpy.types.ShaderNodeGroup)
    nested.node_tree = group
    mesh = bpy.data.meshes.new("Panel")
    mesh.materials.append(material)
    foreground.objects.link(bpy.data.objects.new("Panel", mesh))
    shown, background = scene.view_layers[0], scene.view_layers.new("Background")
    background.layer_collection.children[foreground.name].exclude = True
    own = shown.aovs.add()
    own.name, own.type = "Ink", "VALUE"

    with ExitStack() as scope:
        settled(add_used_passes(scene, scope=scope))
        assert [(pass_.name, pass_.type) for layer in (shown, background) for pass_ in layer.aovs] == [("Ink", "COLOR")]
    assert [(pass_.name, pass_.type) for pass_ in shown.aovs] == [("Ink", "VALUE")]
