"""Remove a middle grade from an installed Darkroom stack."""

import bpy
from expression import Some

from rasm.addons.lifecycle.identity import Identity
from rasm.blender_host.plugin import Extension
from rasm.compositing.effects.inputs import entered
from rasm.compositing.effects.records import Entry
from rasm.compositing.stacks.commands import edit_layer
from rasm.compositing.stacks.layers import LayerStack
from rasm.compositing.stacks.service import LayerStackService
from rasm.datablocks.operators import call_operator
from rasm.nodes.trees.links import endpoints
from rasm.nodes.trees.ownership import owned
from rasm.testing.bench import BenchmarkFixture, digest_bytes
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_remove_middle_grade(benchmark: BenchmarkFixture, extension: Extension, identity: Identity, camera_scene: bpy.types.Scene) -> None:
    """Time the editor command that removes a grade and reindexes later controls."""
    catalog = extension.module("catalog").effect_chain
    stacks: LayerStackService = settled(catalog.stacks.bound(identity))
    layers = extension.module(LayerStack.__module__)
    inputs = extension.module(entered.__module__)
    mix = extension.module("color.stock").MIX
    grade = tuple(extension.vendored(Entry)(settled(catalog.rows.keyed[key].seeded(camera_scene))) for key in ("exposure", "primary", "curves"))
    base = layers.StackLayer("beauty", "Beauty", layers.RenderPass(layer=camera_scene.view_layers[0].name))
    adjustments = tuple(layers.StackLayer(f"grade_{index}", name, layers.Adjustment(), grade) for index, name in enumerate(("Balance", "Highlights", "Midtones", "Shadows", "Finish")))
    target = 1 + len(adjustments) // 2
    before = layers.LayerStack((base, *adjustments))
    edited = before.layers[target]
    after = layers.LayerStack((*before.layers[:target], layers.StackLayer(edited.key, edited.name, edited.source, (grade[0], grade[2])), *before.layers[target + 1 :]))

    tree = settled(stacks.made(camera_scene, bpy.context))
    entry, _ = settled(stacks.head(camera_scene))
    command = catalog.stack_editor.operating[identity][extension.vendored(edit_layer)]
    params = {"layer": target, "entry": 1, "action": layers.Edit.REMOVE.name}
    shifted = inputs.path_key(edited.places[1], mix)
    prior = inputs.path_key(edited.places[2], mix)
    retained_mix = 0.375

    def restored() -> None:
        settled(stacks.reconciled(camera_scene, tree, bpy.context, record=Some(before)))
        settled(inputs.entered(identity, entry, {shifted: 0.625, prior: retained_mix}))

    def removed() -> frozenset[str]:
        return settled(call_operator(identity.name(bpy.types.Operator, command.key), params))

    restored()
    source = extension.vendored(owned)(tree, identity.manifest.id)[base.node].as_pointer()
    blocks = len(tuple(bpy.data.all_ids))
    assert benchmark.pedantic(removed, setup=restored, rounds=24, warmup_rounds=2) == {"FINISHED"}
    assert len(tuple(bpy.data.all_ids)) <= blocks
    assert settled(stacks.read(tree)) == after
    assert inputs.valued(settled(inputs.captured(identity, entry)))[shifted] == retained_mix
    assert extension.vendored(owned)(tree, identity.manifest.id)[base.node].as_pointer() == source
    assert all(link.is_valid for link in tree.links)
    links = sorted((source.name, outlet.identifier, target.name, inlet.identifier) for source, outlet, target, inlet in map(endpoints, tree.links))
    benchmark.extra_info["digest"] = digest_bytes(repr(links).encode())
