"""Remove a middle grade from an installed Darkroom stack."""

import bpy

from rasm.addons.addon import Addon
from rasm.blender_host.plugin import Extension, no_datablock_leaks
from rasm.compositing.effects.color.curves import Curves
from rasm.compositing.effects.color.exposure import Exposure
from rasm.compositing.effects.color.primary import PrimaryGrade
from rasm.compositing.effects.declaration import Entry
from rasm.compositing.stacks.layers import LayerStack
from rasm.compositing.stacks.store import SceneStacks
from rasm.datablocks.operators import call_operator
from rasm.nodes.trees.keys import KeyedTree
from rasm.nodes.trees.links import endpoints
from rasm.testing.bench import BenchmarkFixture, digest_bytes
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_remove_middle_grade(benchmark: BenchmarkFixture, extension: Extension, addon: Addon, camera_scene: bpy.types.Scene) -> None:
    """Time the editor command that removes one grade of a layer amid others."""
    chain = extension.module("catalog").effect_chain
    layers, entry = extension.module(LayerStack.__module__), extension.vendored(Entry)
    selected = ((Exposure, 1.0), (PrimaryGrade, 0.625), (Curves, 0.375))
    effects = ((settled(chain.catalog.find(extension.vendored(kind))), opacity) for kind, opacity in selected)
    grade = tuple(entry(settled(effect.seeded(camera_scene))).mixed(opacity) for effect, opacity in effects)
    base = layers.StackLayer("Beauty", layers.RenderPass(layer=camera_scene.view_layers[0].name))
    before = layers.LayerStack((base, *(layers.StackLayer(name, effects=grade) for name in ("Balance", "Highlights", "Midtones", "Shadows", "Finish"))))
    target = before.layers[3]
    after = settled(before.removed(layers.StackPlace(target.key, target.effects[1].key)))

    stack = settled(extension.vendored(SceneStacks)(chain.commands.on(addon, camera_scene)).add(before))
    tree = settled(stack.group)
    editor = chain.stack_editor.layers
    command = editor.operators[editor.edit_layer]
    params = {"layer": target.key, "effect": target.effects[1].key, "action": "REMOVE"}

    def restored() -> None:
        settled(stack.write(before))

    def removed() -> frozenset[str]:
        return settled(call_operator(command.idname(addon), params))

    restored()
    source_key = before.layers[0].node
    source = extension.vendored(KeyedTree).of(tree, addon.manifest.id).nodes[source_key].as_pointer()
    with no_datablock_leaks():
        assert benchmark.pedantic(removed, setup=restored, rounds=24, warmup_rounds=2) == {"FINISHED"}
    held = settled(stack.read())
    assert [[found.key for found in layer.effects] for layer in held.layers] == [[found.key for found in layer.effects] for layer in after.layers]
    assert held.effects[target.effects[2].key][1].blend == grade[2].blend
    assert extension.vendored(KeyedTree).of(tree, addon.manifest.id).nodes[source_key].as_pointer() == source
    assert all(link.is_valid for link in tree.links)
    links = sorted((source.name, outlet.identifier, target.name, inlet.identifier) for source, outlet, target, inlet in map(endpoints, tree.links))
    benchmark.extra_info["digest"] = digest_bytes(repr(links).encode())
