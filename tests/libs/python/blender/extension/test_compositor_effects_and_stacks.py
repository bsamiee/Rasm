"""Compositor `SceneEffects` phases/rivals/holds/pinned/working-space conversion, `LayerStack` solo/matte/edits/nested service, and `recipes` lock projection."""

from copy import replace

import bpy
from expression import NOTHING, Ok, Some
import pytest

from rasm.blender_host.plugin import Registered
from rasm.compositing.effects.camera_inputs import FRAME_METERS
from rasm.compositing.effects.entries import Enabled, Toward
from rasm.compositing.effects.holds import Holds
from rasm.compositing.effects.inputs import captured, valued
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.order import Phase
from rasm.compositing.effects.recipes import recorded, Valued
from rasm.compositing.effects.records import Entry, PassThrough
from rasm.compositing.effects.registration import SceneEffects
from rasm.compositing.stacks.layers import Adjustment, Edit, LayerStack, RenderPass, StackLayer, StackTarget
from rasm.compositing.stacks.registration import LayerStacks
from rasm.datablocks.rna.units import parse_length
from rasm.datablocks.snapshots.records import Snapshot
from rasm.nodes.interfaces.declarations import Interface
from rasm.nodes.interfaces.ports import Socket
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [MODELS] ---------------------------------------------------------------------------


class _FirstEffect(PassThrough, frozen=True, kw_only=True):
    """Phase 1 pointwise effect."""


class _RivalA(PassThrough, frozen=True, kw_only=True):
    """Exclusive rival A in phase 2."""

    gain: float = 1.0


class _RivalB(PassThrough, frozen=True, kw_only=True):
    """Exclusive rival B sharing phase 2 rank with `_RivalA`."""


class _TailEffect(PassThrough, frozen=True, kw_only=True):
    """Phase 3 non-pointwise effect holding a scene setting."""


# --- [OPERATIONS] -----------------------------------------------------------------------


def _offered_bundle() -> tuple[SceneEffects, CompositorEffect, CompositorEffect, CompositorEffect, CompositorEffect]:
    first = CompositorEffect(_FirstEffect, interface=Interface(inputs=(Socket(key="tint", kind=bpy.types.NodeSocketColor, default_value=(0.5, 0.25, 0.1, 1.0)),)), pointwise=True)
    rival_a = CompositorEffect(_RivalA, pointwise=True)
    rival_b = CompositorEffect(_RivalB, pointwise=True)
    tail = CompositorEffect(_TailEffect, holds=Holds(scene=Snapshot.of(bpy.types.Scene, {("render", "use_compositing"): True, ("render", "film_transparent"): True})))
    offered = SceneEffects(phases=(Phase(key="first", members=(first,)), Phase(key="rivals", members=((rival_a, rival_b),)), Phase(key="last", members=(tail,))))
    return offered, first, rival_a, rival_b, tail


def test_offered_effects_phase_rank_rivals_holds_and_ownership_modes(registered: Registered, scene: bpy.types.Scene) -> None:
    """`SceneEffects` enforces phase ranks, exclusive rivals, shared vs personal group ownership, `pointwise` filtering, and last-entry `Holds` release."""
    offered, first, rival_a, rival_b, tail = _offered_bundle()
    active = registered((offered,))

    shared_own, personal_own = rival_a.ownerships
    assert rival_a.ownership(Entry(_RivalA())) == shared_own
    assert rival_a.ownership(Entry(_RivalA(gain=2.0))) == personal_own

    scene.render.film_transparent = False
    tail_entry = settled(offered.placed(active, scene, tail, Entry(_TailEffect())))
    assert scene.render.film_transparent is True
    first_entry = settled(offered.placed(active, scene, first, Entry(_FirstEffect())))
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
    """`LayerStack.composited` enforces visibility, solo, and track-matte consumption; `edited` remaps layers, effects, and masks cleanly."""
    l0 = StackLayer("layer_1", "Base", RenderPass(layer="ViewLayer"), (Entry(_FirstEffect()), Entry(_RivalA())))
    l1 = StackLayer(key="layer_2", name="MatteSource", source=Adjustment())
    l2 = StackLayer(key="layer_3", name="MattedTop", source=Adjustment(), matte=True)
    l3 = StackLayer(key="layer_4", name="Hidden", source=Adjustment(), visible=False)
    stack = LayerStack((l0, l1, l2, l3))

    assert [layer.key for layer, _ in stack.composited()] == ["layer_1", "layer_3"]
    assert stack.composited()[1][1] == Some(l1)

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
    assert len(dup_fx.layers[0].effects) == 3

    masked = settled(stack.masked(saved_layer, 2))
    assert masked.layers[0].blend.masks == 2
    rm_mask, _, _ = settled(masked.edited(Edit.REMOVE, replace(saved_layer, mask=0), Ok))
    assert rm_mask.layers[0].blend.masks == 1

    fx_masked = settled(stack.masked(first_effect, 1))
    rm_fx_mask, _, _ = settled(fx_masked.edited(Edit.REMOVE, replace(first_effect, mask=0), Ok))
    assert rm_fx_mask.layers[0].effects[0].blend.masks == 0
    refused(stack.layer(99), Reason.ABSENT)


def test_layer_stack_service_builds_reconciles_and_collects_stages(registered: Registered, scene: bpy.types.Scene) -> None:
    """The first compositor entry holds a live, editable stack."""
    offered, *_ = _offered_bundle()
    stacks = LayerStacks(rows=offered)
    active = registered((offered, stacks))
    service = settled(stacks.bound(active))

    tree = settled(service.made(scene, bpy.context))
    entry, head_tree = settled(service.head(scene))
    assert head_tree == tree
    assert entry == scene.compositor_effects[0]

    layer = StackLayer("layer_1", "Main", RenderPass(layer=scene.view_layers[0].name), (Entry(_FirstEffect()),))
    desired = LayerStack((layer,))
    settled(service.reconciled(scene, tree, bpy.context, record=Some(desired)))
    assert settled(service.read(tree)) == desired


def test_recipes_recorded_captures_owned_entries_enables_and_values(registered: Registered, scene: bpy.types.Scene) -> None:
    """`recorded` captures owned stack entries, their `Enabled` flags."""
    offered, first, rival_a, *_ = _offered_bundle()
    active = registered((offered,))
    e1 = settled(offered.placed(active, scene, first, Entry(_FirstEffect())))
    e2 = settled(offered.placed(active, scene, rival_a, Entry(_RivalA(gain=2.5))))
    e1.enable_for_preview = False

    cap = settled(recorded(offered, active, scene))
    assert list(cap) == [e1.name, e2.name]
    assert cap[e1.name].enables == frozenset({Enabled.RENDER})
    assert cap[e2.name].enables == frozenset(Enabled)
    assert isinstance(cap[e2.name], Valued)
    assert cap[e2.name].structure == Entry(_RivalA(gain=2.5))
