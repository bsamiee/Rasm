"""Preserve authored compositor entries, layer order, and scene settings."""

from copy import replace
from typing import Annotated

import bpy
from expression import NOTHING, Ok, Some
import pytest

from rasm.blender_host.addons import Registered
from rasm.compositing.effects.camera_inputs import FRAME_METERS
from rasm.compositing.effects.entries import Toward
from rasm.compositing.effects.inputs import captured, entered, valued
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.order import Phase
from rasm.compositing.effects.presets import applied, recorded, Valued
from rasm.compositing.effects.records import Entry, PassThrough
from rasm.compositing.effects.registration import SceneEffects
from rasm.compositing.effects.scene_settings import Holds
from rasm.compositing.stacks.layers import Adjustment, Edit, LayerStack, RenderPass, StackLayer, StackTarget
from rasm.compositing.stacks.registration import LayerStacks
from rasm.datablocks.rna.units import parse_length
from rasm.datablocks.snapshots.records import Snapshot
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.interfaces.sockets import Fixed
from rasm.records.faults import Reason
from rasm.render.compositor_effects import Enabled
from rasm.testing.outcomes import refused, settled

# --- [FIXTURES] -------------------------------------------------------------------------


class _FirstEffect(PassThrough, frozen=True, kw_only=True):
    """Pointwise effect in the first phase."""

    tint: Annotated[tuple[float, float, float, float], bpy.types.NodeSocketColor] = (0.5, 0.25, 0.1, 1.0)


class _RivalA(PassThrough, frozen=True, kw_only=True):
    """Define the configurable member of a mutually exclusive phase."""

    gain: Annotated[float, Fixed] = 1.0


class _RivalB(PassThrough, frozen=True, kw_only=True):
    """Define the alternate member of a mutually exclusive phase."""


class _TailEffect(PassThrough, frozen=True, kw_only=True):
    """Define the trailing effect that holds scene settings."""


def _offered_bundle() -> tuple[SceneEffects, CompositorEffect, CompositorEffect, CompositorEffect, CompositorEffect]:
    first = CompositorEffect(_FirstEffect, pointwise=True)
    rival_a = CompositorEffect(_RivalA, pointwise=True)
    rival_b = CompositorEffect(_RivalB, pointwise=True)
    tail = CompositorEffect(_TailEffect, holds=Holds(scene=Snapshot.of(bpy.types.Scene, {("render", "use_compositing"): True, ("render", "film_transparent"): True})))
    offered = SceneEffects(phases=(Phase(key="first", members=(first,)), Phase(key="rivals", members=((rival_a, rival_b),)), Phase(key="last", members=(tail,))))
    return offered, first, rival_a, rival_b, tail


# --- [TESTS] ----------------------------------------------------------------------------


def test_offered_effects_phase_rank_rivals_holds_and_ownership_modes(registered: Registered, scene: bpy.types.Scene) -> None:
    """Order native entries and hold scene settings until the last owner leaves."""
    offered, first, rival_a, rival_b, tail = _offered_bundle()
    active = registered((offered,))

    shared_first, _ = first.ownerships
    assert first.ownership(Entry(_FirstEffect(tint=(1.0, 0.0, 0.0, 1.0)))) == shared_first
    shared_own, personal_own = rival_a.ownerships
    assert rival_a.ownership(Entry(_RivalA())) == shared_own
    assert rival_a.ownership(Entry(_RivalA(gain=2.0))) == personal_own

    scene.render.use_compositing = True
    scene.render.film_transparent = False
    tail_entry = settled(offered.placed(active, scene, tail, Entry(_TailEffect())))
    assert scene.render.film_transparent is True
    tinted = _FirstEffect(tint=(0.75, 0.5, 0.125, 1.0))
    first_entry = settled(offered.placed(active, scene, first, Entry(tinted)))
    assert settled(first.read(active, first_entry)).record == tinted
    settled(entered(active, first_entry, {"tint": (0.25, 0.5, 0.75, 1.0)}))
    assert settled(first.read(active, first_entry)).record == _FirstEffect(tint=(0.25, 0.5, 0.75, 1.0))
    rival_entry = settled(offered.placed(active, scene, rival_a, Entry(_RivalA())))

    scene.unit_settings.scale_length = 0.5
    scene.unit_settings.system = "IMPERIAL"
    settled(first.refreshed(active, scene, first_entry))
    assert settled(parse_length(scene, "2 ft 6 in")) == pytest.approx(1.524)
    assert valued(settled(captured(active, first_entry)))[FRAME_METERS.key] == 0.5

    scene.unit_settings.system = "NONE"
    settled(first.refreshed(active, scene, first_entry))
    assert settled(parse_length(scene, " 3 / 2 ")) == 1.5
    assert valued(settled(captured(active, first_entry)))[FRAME_METERS.key] == 1.0

    assert [held.entry.name for held in offered.owned(active, scene)] == [first_entry.name, rival_entry.name, tail_entry.name]
    assert settled(offered.placed(active, scene, rival_b, Entry(_RivalB()))) == rival_entry

    settled(offered.moved(active, scene, tail_entry.name, Some(Toward.UP)))
    assert [held.entry.name for held in offered.owned(active, scene)] == [first_entry.name, tail_entry.name, rival_entry.name]
    settled(offered.moved(active, scene, tail_entry.name, NOTHING))
    assert [held.entry.name for held in offered.owned(active, scene)] == [first_entry.name, rival_entry.name, tail_entry.name]

    settled(offered.pointwise(active, first_entry))
    refused(offered.pointwise(active, tail_entry), Reason.OUTSIDE)

    second_tail = settled(offered.placed(active, scene, tail, Entry(_TailEffect())))
    settled(offered.removed(active, scene, tail_entry.name))
    assert scene.render.film_transparent is True
    settled(offered.removed(active, scene, second_tail.name))
    assert scene.render.film_transparent is False


def test_layer_stack_composited_solo_matte_and_edited_index_remapping() -> None:
    """Resolve matte consumption, solo, and edit positions."""
    l0 = StackLayer("layer_1", "Base", RenderPass(layer="ViewLayer"), (Entry(_FirstEffect()), Entry(_RivalA())))
    l1 = StackLayer(key="layer_2", name="MatteSource", source=Adjustment())
    l2 = StackLayer(key="layer_3", name="MattedTop", source=Adjustment(), matte=True)
    l3 = StackLayer(key="layer_4", name="Hidden", source=Adjustment(), visible=False)
    stack = LayerStack((l0, l1, l2, l3))

    assert stack.composited() == ((l0, NOTHING), (l2, Some(l1)))

    hidden_matte = LayerStack((l0, l1, replace(l2, visible=False)))
    assert [layer.key for layer, _ in hidden_matte.composited()] == ["layer_1", "layer_2"]

    solo_stack = LayerStack((l0, replace(l1, solo=True), l2))
    assert [layer.key for layer, _ in solo_stack.composited()] == ["layer_2"]
    assert next(stack.fresh()) == "layer_5"

    saved_layer = StackTarget(layer=0)
    first_effect = replace(saved_layer, entry=0)
    edited_stack, active_idx, order = settled(stack.edited(Edit.UP, saved_layer, Ok))
    assert [layer.key for layer in edited_stack.layers[:2]] == ["layer_2", "layer_1"]
    assert active_idx == 1
    assert order[:2] == (Some(1), Some(0))

    dup_fx, _, _ = settled(stack.edited(Edit.DUPLICATE, first_effect, Ok))
    assert dup_fx.layers[0].effects == (Entry(_FirstEffect()), Entry(_FirstEffect()), Entry(_RivalA()))

    masked = settled(stack.masked(saved_layer, 2))
    assert masked.layers[0].blend.masks == 2
    rm_mask, _, _ = settled(masked.edited(Edit.REMOVE, replace(saved_layer, mask=0), Ok))
    assert rm_mask.layers[0].blend.masks == 1

    fx_masked = settled(stack.masked(first_effect, 1))
    rm_fx_mask, _, _ = settled(fx_masked.edited(Edit.REMOVE, replace(first_effect, mask=0), Ok))
    assert rm_fx_mask.layers[0].effects[0].blend.masks == 0
    refused(stack.layer(99), Reason.ABSENT)


def test_layer_stack_service_keeps_live_inputs_when_switching_stacks(registered: Registered, scene: bpy.types.Scene) -> None:
    """Restore artist inputs when reattaching a stored compositor stack."""
    offered, *_ = _offered_bundle()
    stacks = LayerStacks(rows=offered)
    active = registered((offered, stacks))
    service = settled(stacks.bound(active))

    tree = settled(service.made(scene, bpy.context))
    entry, head_tree = settled(service.head(scene))
    assert head_tree == tree
    assert entry == scene.compositor_effects[0]

    rendered = RenderPass(layer=scene.view_layers[0].name)
    layer = StackLayer("layer_1", "Main", rendered, (Entry(_FirstEffect()),))
    desired = LayerStack((layer,))
    settled(service.reconciled(scene, tree, bpy.context, record=Some(desired)))
    source = next(node for node in tree.nodes if isinstance(node, bpy.types.CompositorNodeRLayers))
    assert (source.scene, source.layer) == (scene, rendered.layer)
    tint = item_key(layer.places[0], "tint")
    color = (0.75, 0.5, 0.125, 1.0)
    settled(entered(active, entry, {tint: color}))

    alternate = settled(service.made(scene, bpy.context))
    assert alternate != tree
    assert settled(service.head(scene)) == (entry, alternate)
    settled(service.switched(scene, tree, bpy.context))
    assert settled(service.head(scene)) == (entry, tree)
    assert settled(service.read(tree)) == desired
    assert valued(settled(captured(active, entry)))[tint] == color


def test_recipes_apply_sparse_changes_with_entry_and_enable_locks(registered: Registered, scene: bpy.types.Scene) -> None:
    """Apply sparse recipe edits while preserving locked entries and flags."""
    offered, first, rival_a, *_ = _offered_bundle()
    active = registered((offered,))
    e1 = settled(offered.placed(active, scene, first, Entry(_FirstEffect())))
    e2 = settled(offered.placed(active, scene, rival_a, Entry(_RivalA(gain=2.5))))
    e1.enable_for_preview = False

    cap = settled(recorded(offered, active, scene))
    assert list(cap) == [e1.name, e2.name]
    assert cap[e1.name].enables == frozenset({Enabled.RENDER})
    assert cap[e2.name].enables == frozenset(Enabled)
    assert cap[e2.name].structure == Entry(_RivalA(gain=2.5))
    updated = Entry(_RivalA(gain=4.0))
    recipe = {e2.name: Valued(updated, enables=frozenset()), e1.name: Valued(Entry(_FirstEffect()), enables=frozenset(Enabled))}

    scene.compositor_effects.active = e1
    settled(applied(offered, active, scene, recipe, locks={e1.name: frozenset({()}), e2.name: frozenset({Enabled.PREVIEW.descriptor.path})}))

    result = settled(recorded(offered, active, scene))
    assert list(result) == [e1.name, e2.name]
    assert result[e1.name] == cap[e1.name]
    assert (result[e2.name].structure, result[e2.name].enables) == (updated, frozenset({Enabled.PREVIEW}))
    assert scene.compositor_effects.active == e1
