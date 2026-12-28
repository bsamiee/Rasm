"""Remove a middle grade from an installed Darkroom stack."""

import bpy

from rasm.addons.addon import Addon
from rasm.blender_host.plugin import Extension
from rasm.compositing.effects.declaration import Entry
from rasm.compositing.operations.blending import Blend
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
    layers, entry, blend = extension.module(LayerStack.__module__), extension.vendored(Entry), extension.vendored(Blend)
    records = tuple(settled(chain.catalog.keyed[key].seeded(camera_scene)) for key in ("exposure", "primary_grade", "curves"))
    grade = tuple(entry(record, blend=blend(opacity=opacity)) for record, opacity in zip(records, (1.0, 0.625, 0.375), strict=True))
    base = layers.StackLayer("Beauty", layers.RenderPass(layer=camera_scene.view_layers[0].name))
    before = layers.LayerStack((base, *(layers.StackLayer(name, layers.Adjustment(), grade) for name in ("Balance", "Highlights", "Midtones", "Shadows", "Finish"))))
    target = before.layers[3]
    after = settled(before.removed(layers.StackPlace(target.key, target.effects[1].key)))

    stack = settled(extension.vendored(SceneStacks)(chain.commands.on(addon, camera_scene)).add(before))
    tree = settled(stack.group)
    command = chain.stack_editor.layers.operators["edit_layer"]
    params = {"layer": target.key, "effect": target.effects[1].key, "action": "REMOVE"}

    def restored() -> None:
        settled(stack.write(before))

    def removed() -> frozenset[str]:
        return settled(call_operator(addon.name(bpy.types.Operator, command.key), params))

    restored()
    source = extension.vendored(KeyedTree).of(tree, addon.manifest.id).nodes[before.layers[0].node].as_pointer()
    blocks = len(tuple(bpy.data.all_ids))
    assert benchmark.pedantic(removed, setup=restored, rounds=24, warmup_rounds=2) == {"FINISHED"}
    assert len(tuple(bpy.data.all_ids)) <= blocks
    held = settled(stack.read())
    assert [[found.key for found in layer.effects] for layer in held.layers] == [[found.key for found in layer.effects] for layer in after.layers]
    assert held.effects[target.effects[2].key][1].blend == grade[2].blend
    assert extension.vendored(KeyedTree).of(tree, addon.manifest.id).nodes[before.layers[0].node].as_pointer() == source
    assert all(link.is_valid for link in tree.links)
    links = sorted((source.name, outlet.identifier, target.name, inlet.identifier) for source, outlet, target, inlet in map(endpoints, tree.links))
    benchmark.extra_info["digest"] = digest_bytes(repr(links).encode())
