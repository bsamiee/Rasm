"""Remove a middle grade from an installed Darkroom stack."""

import bpy
from expression import Some

from rasm.addons.lifecycle.identity import Identity
from rasm.blender_host.bench.scenes import digest_node_tree
from rasm.blender_host.plugin import CallOp, Installed
from rasm.blender_host.telemetry import no_datablock_leaks
from rasm.compositing.effects.inputs import entered
from rasm.compositing.effects.records import Entry
from rasm.compositing.stacks.commands import edit_layer
from rasm.compositing.stacks.layers import LayerStack
from rasm.compositing.stacks.service import LayerStackService
from rasm.nodes.trees.ownership import owned
from rasm.testing.bench import BenchmarkFixture
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_remove_middle_grade(benchmark: BenchmarkFixture, installed: Installed, identity: Identity, call_op: CallOp, camera_scene: bpy.types.Scene) -> None:
    """Time the editor command that removes a grade and reindexes later controls."""
    catalog = installed("catalog").effect_chain
    stacks: LayerStackService = settled(catalog.stacks.bound(identity))
    layers = installed(LayerStack.__module__)
    inputs = installed(entered.__module__)
    mix = installed("color.stock").MIX
    grade = tuple(installed.symbol(Entry)(settled(catalog.rows.keyed[key].seeded(camera_scene))) for key in ("exposure", "primary", "curves"))
    base = layers.StackLayer("beauty", "Beauty", layers.RenderPass(layer=camera_scene.view_layers[0].name))
    adjustments = tuple(layers.StackLayer(f"grade_{index}", name, layers.Adjustment(), grade) for index, name in enumerate(("Balance", "Highlights", "Midtones", "Shadows", "Finish")))
    target = 1 + len(adjustments) // 2
    before = layers.LayerStack((base, *adjustments))
    edited = before.layers[target]
    after = layers.LayerStack((*before.layers[:target], layers.StackLayer(edited.key, edited.name, edited.source, (grade[0], grade[2])), *before.layers[target + 1 :]))

    tree = settled(stacks.made(camera_scene, bpy.context))
    entry, _ = settled(stacks.head(camera_scene))
    command = catalog.stack_editor.operating[identity][installed.symbol(edit_layer)]
    params = {"layer": target, "entry": 1, "action": layers.Edit.REMOVE.name}
    shifted = inputs.path_key(edited.places[1], mix)
    prior = inputs.path_key(edited.places[2], mix)
    retained_mix = 0.375

    def restored() -> None:
        settled(stacks.reconciled(camera_scene, tree, bpy.context, record=Some(before)))
        settled(inputs.entered(identity, entry, {shifted: 0.625, prior: retained_mix}))

    def removed() -> frozenset[str]:
        return settled(call_op(identity, command.key, params))

    restored()
    source = installed.symbol(owned)(tree, identity.manifest.id)[base.node].as_pointer()
    with no_datablock_leaks(label="grade removal"):
        assert benchmark.pedantic(removed, setup=restored, rounds=24, warmup_rounds=2) == {"FINISHED"}
    assert settled(stacks.read(tree)) == after
    assert inputs.valued(settled(inputs.captured(identity, entry)))[shifted] == retained_mix
    assert installed.symbol(owned)(tree, identity.manifest.id)[base.node].as_pointer() == source
    assert all(link.is_valid for link in tree.links)
    benchmark.extra_info["digest"] = digest_node_tree(tree)
