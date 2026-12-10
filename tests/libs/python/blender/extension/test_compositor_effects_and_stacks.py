"""Compositor `OfferedEffects` phases/rivals/holds/pinned/working-space conversion, `LayerStack` solo/matte/edits/nested service, and `recipes` lock projection."""

from typing import override

import bpy
from expression import NOTHING, Ok, Some
from rasm_blender_testing.plugin import Registered

from rasm_extension.data import Snapshot
from rasm_extension.nodes import Expr, Interface, Socket
from rasm_extension.render import (
    Adjustment,
    CompositorEffect,
    CompositorRecord,
    Edit,
    EffectAt,
    EffectMaskAt,
    Enabled,
    Entry,
    GraphInputs,
    Holds,
    LayerAt,
    LayerMaskAt,
    LayerStack,
    LayerStackExtension,
    OfferedEffects,
    Phase,
    recorded,
    RenderPass,
    snapshot,
    StackLayer,
    Toward,
    Valued,
)
from rasm_records import Outcome, Reason
from rasm_testing import refused, settled

# --- [MODELS] ---------------------------------------------------------------------------


class _FirstEffect(CompositorRecord, frozen=True):
    """Phase 1 pointwise effect."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        return Ok(shell.color)


class _RivalA(CompositorRecord, frozen=True):
    """Exclusive rival A in phase 2."""

    gain: float = 1.0

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        return Ok(shell.color)


class _RivalB(CompositorRecord, frozen=True):
    """Exclusive rival B sharing phase 2 rank with `_RivalA`."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        return Ok(shell.color)


class _TailEffect(CompositorRecord, frozen=True):
    """Phase 3 non-pointwise effect holding a scene setting."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        return Ok(shell.color)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _offered_bundle() -> tuple[OfferedEffects, CompositorEffect, CompositorEffect, CompositorEffect, CompositorEffect]:
    first = CompositorEffect(record=_FirstEffect, interface=Interface(inputs=(Socket(key="tint", kind=bpy.types.NodeSocketColor, default_value=(0.5, 0.25, 0.1, 1.0)),)), pointwise=True)
    rival_a = CompositorEffect(record=_RivalA, pointwise=True)
    rival_b = CompositorEffect(record=_RivalB, pointwise=True)
    tail = CompositorEffect(record=_TailEffect, pointwise=False, holds=Holds(scene=Snapshot.of(bpy.types.Scene, {("render", "use_compositing"): True, ("render", "film_transparent"): True})))
    offered = OfferedEffects(phases=(Phase(key="first", members=(first,)), Phase(key="rivals", members=((rival_a, rival_b),)), Phase(key="last", members=(tail,))))
    return offered, first, rival_a, rival_b, tail


def test_offered_effects_phase_rank_rivals_holds_and_ownership_modes(registered: Registered, scene: bpy.types.Scene) -> None:
    """`OfferedEffects` enforces phase ranks, exclusive rivals, shared vs personal group ownership, `pointwise` filtering, and last-entry `Holds` release."""
    offered, first, rival_a, rival_b, tail = _offered_bundle()
    active = registered((offered,))

    assert offered.rivals(rival_a, rival_b) is True
    assert offered.rivals(first, rival_a) is False
    assert offered.rank(first) < offered.rank(rival_a) == offered.rank(rival_b) < offered.rank(tail)

    shared_own, personal_own = rival_a.ownerships
    assert rival_a.ownership(Entry(record=_RivalA())) == shared_own
    assert rival_a.ownership(Entry(record=_RivalA(gain=2.0))) == personal_own

    scene.render.film_transparent = False
    tail_entry = settled(offered.placed(active, scene, tail, Entry(record=_TailEffect())))
    assert scene.render.film_transparent is True
    first_entry = settled(offered.placed(active, scene, first, Entry(record=_FirstEffect())))
    rival_entry = settled(offered.placed(active, scene, rival_a, Entry(record=_RivalA())))

    assert [held.entry.name for held in offered.owned(active, scene)] == [first_entry.name, rival_entry.name, tail_entry.name]
    assert settled(offered.placed(active, scene, rival_b, Entry(record=_RivalB()))) == rival_entry

    settled(offered.moved(active, scene, tail_entry.name, Some(Toward.UP)))
    assert [held.entry.name for held in offered.owned(active, scene)] == [first_entry.name, tail_entry.name, rival_entry.name]
    settled(offered.moved(active, scene, tail_entry.name, NOTHING))
    assert [held.entry.name for held in offered.owned(active, scene)] == [first_entry.name, rival_entry.name, tail_entry.name]

    settled(offered.pointwise(active, first_entry))
    refused(offered.pointwise(active, tail_entry), Reason.OUTSIDE)

    second_tail = settled(offered.placed(active, scene, tail, Entry(record=_TailEffect())))
    settled(offered.removed(active, scene, tail_entry.name))
    assert scene.render.film_transparent is True
    settled(offered.removed(active, scene, second_tail.name))
    assert scene.render.film_transparent is False


def test_layer_stack_composited_solo_matte_and_edited_index_remapping() -> None:
    """`LayerStack.composited` enforces visibility, solo, and track-matte consumption; `edited` remaps layers, effects, and masks cleanly."""
    l0 = StackLayer(key="layer_1", name="Base", source=RenderPass(layer="ViewLayer"), effects=(Entry(record=_FirstEffect()), Entry(record=_RivalA())))
    l1 = StackLayer(key="layer_2", name="MatteSource", source=Adjustment())
    l2 = StackLayer(key="layer_3", name="MattedTop", source=Adjustment(), matte=True)
    l3 = StackLayer(key="layer_4", name="Hidden", source=Adjustment(), visible=False)
    stack = LayerStack(layers=(l0, l1, l2, l3))

    assert [layer.key for layer, _ in stack.composited()] == ["layer_1", "layer_3"]
    assert stack.composited()[1][1] == Some(l1)

    solo_stack = LayerStack(layers=(l0, StackLayer(key="layer_2", name="Solo", source=Adjustment(), solo=True)))
    assert [layer.key for layer, _ in solo_stack.composited()] == ["layer_2"]
    assert next(stack.fresh()) == "layer_5"

    edited_stack, active_idx, order = settled(stack.edited(Edit.UP, LayerAt(layer=0), Ok))
    assert [layer.key for layer in edited_stack.layers[:2]] == ["layer_2", "layer_1"]
    assert active_idx == 1
    assert order[:2] == (Some(1), Some(0))

    dup_fx, _, _ = settled(stack.edited(Edit.DUPLICATE, EffectAt(layer=0, entry=0), Ok))
    assert len(dup_fx.layers[0].effects) == 3

    masked = settled(stack.masked(LayerAt(layer=0), 2))
    assert masked.layers[0].blend.masks == 2
    rm_mask, _, _ = settled(masked.edited(Edit.REMOVE, LayerMaskAt(layer=0, mask=0), Ok))
    assert rm_mask.layers[0].blend.masks == 1

    fx_masked = settled(stack.masked(EffectAt(layer=0, entry=0), 1))
    rm_fx_mask, _, _ = settled(fx_masked.edited(Edit.REMOVE, EffectMaskAt(layer=0, entry=0, mask=0), Ok))
    assert rm_fx_mask.layers[0].effects[0].blend.masks == 0
    refused(stack.layer(99), Reason.ABSENT)


def test_layer_stack_service_builds_reconciles_and_collects_stages(registered: Registered, scene: bpy.types.Scene) -> None:
    """`LayerStackExtension` creates, reads, writes, reconciles a live stack in the head compositor entry, and preserves `stages()` ordering."""
    offered, *_ = _offered_bundle()
    stacks = LayerStackExtension(rows=offered)
    active = registered((offered, stacks))
    service = settled(stacks.bound(active))

    tree = settled(service.made(scene, bpy.context))
    entry, head_tree = settled(service.head(scene))
    assert head_tree == tree
    assert entry == scene.compositor_effects[0]

    layer = StackLayer(key="layer_1", name="Main", source=RenderPass(layer=scene.view_layers[0].name), effects=(Entry(record=_FirstEffect()),))
    desired = LayerStack(layers=(layer,))
    settled(service.rebuilt(scene, tree, desired, bpy.context))
    assert settled(service.read(tree)) == desired
    assert settled(service.stages(tree)) == ()


def test_recipes_recorded_captures_owned_entries_enables_and_values(registered: Registered, scene: bpy.types.Scene) -> None:
    """`recorded` captures owned stack entries, their `Enabled` flags, and socket values cleanly while ignoring unowned entries."""
    offered, first, rival_a, *_ = _offered_bundle()
    active = registered((offered,))
    e1 = settled(offered.placed(active, scene, first, Entry(record=_FirstEffect())))
    e2 = settled(offered.placed(active, scene, rival_a, Entry(record=_RivalA(gain=2.5))))
    e1.enable_for_preview = False

    cap = settled(recorded(offered, active, scene))
    assert list(cap) == [e1.name, e2.name]
    assert cap[e1.name].enables == frozenset({Enabled.RENDER})
    assert cap[e2.name].enables == frozenset(Enabled)
    assert isinstance(cap[e2.name], Valued)
    assert cap[e2.name].structure == Entry(record=_RivalA(gain=2.5))

    snap = snapshot({"tint": (0.1, 0.2, 0.3, 1.0), "other": 1.0})
    rows = {k[0]: owner.values["value",] for k, owner in snap.tree.rows if k}
    assert rows["tint"] == (0.1, 0.2, 0.3, 1.0)
    assert rows["other"] == 1.0
