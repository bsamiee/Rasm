"""Compositor `OfferedEffects` phases/rivals/holds/pinned/working-space conversion, `LayerStack` solo/matte/edits/nested service, and `recipes` lock projection."""

from copy import replace

import bpy
from expression import NOTHING, Ok, Some
import pytest

from rasm.blender import render
from rasm.blender.data import Snapshot
from rasm.blender.files import length
from rasm.blender.nodes import Interface, Socket
from rasm.blender_host.plugin import Registered
from rasm.records import Reason
from rasm.testing import refused, settled

# --- [MODELS] ---------------------------------------------------------------------------


class _FirstEffect(render.CompositorRecord, frozen=True, kw_only=True):
    """Phase 1 pointwise effect."""


class _RivalA(render.CompositorRecord, frozen=True, kw_only=True):
    """Exclusive rival A in phase 2."""

    gain: float = 1.0


class _RivalB(render.CompositorRecord, frozen=True, kw_only=True):
    """Exclusive rival B sharing phase 2 rank with `_RivalA`."""


class _TailEffect(render.CompositorRecord, frozen=True, kw_only=True):
    """Phase 3 non-pointwise effect holding a scene setting."""


# --- [OPERATIONS] -----------------------------------------------------------------------


def _offered_bundle() -> tuple[render.OfferedEffects, render.CompositorEffect, render.CompositorEffect, render.CompositorEffect, render.CompositorEffect]:
    first = render.CompositorEffect(record=_FirstEffect, interface=Interface(inputs=(Socket(key="tint", kind=bpy.types.NodeSocketColor, default_value=(0.5, 0.25, 0.1, 1.0)),)), pointwise=True)
    rival_a = render.CompositorEffect(record=_RivalA, pointwise=True)
    rival_b = render.CompositorEffect(record=_RivalB, pointwise=True)
    tail = render.CompositorEffect(record=_TailEffect, holds=render.Holds(scene=Snapshot.of(bpy.types.Scene, {("render", "use_compositing"): True, ("render", "film_transparent"): True})))
    offered = render.OfferedEffects(phases=(render.Phase(key="first", members=(first,)), render.Phase(key="rivals", members=((rival_a, rival_b),)), render.Phase(key="last", members=(tail,))))
    return offered, first, rival_a, rival_b, tail


def test_offered_effects_phase_rank_rivals_holds_and_ownership_modes(registered: Registered, scene: bpy.types.Scene) -> None:
    """`OfferedEffects` enforces phase ranks, exclusive rivals, shared vs personal group ownership, `pointwise` filtering, and last-entry `Holds` release."""
    offered, first, rival_a, rival_b, tail = _offered_bundle()
    active = registered((offered,))

    shared_own, personal_own = rival_a.ownerships
    assert rival_a.ownership(render.Entry(record=_RivalA())) == shared_own
    assert rival_a.ownership(render.Entry(record=_RivalA(gain=2.0))) == personal_own

    scene.render.film_transparent = False
    tail_entry = settled(offered.placed(active, scene, tail, render.Entry(record=_TailEffect())))
    assert scene.render.film_transparent is True
    first_entry = settled(offered.placed(active, scene, first, render.Entry(record=_FirstEffect())))
    rival_entry = settled(offered.placed(active, scene, rival_a, render.Entry(record=_RivalA())))

    scene.unit_settings.scale_length = 0.5
    scene.unit_settings.system = "IMPERIAL"
    settled(first.refreshed(active, scene, first_entry))
    assert settled(length(scene, "2 ft 6 in")) == pytest.approx(1.524)
    assert render.valued(settled(render.captured(active, first_entry)))[render.FRAME_METERS.key] == 0.5

    scene.unit_settings.system = "NONE"
    settled(first.refreshed(active, scene, first_entry))
    assert settled(length(scene, " 3 / 2 ")) == 1.5
    assert render.valued(settled(render.captured(active, first_entry)))[render.FRAME_METERS.key] == 1.0

    assert [held.entry.name for held in offered.owned(active, scene)] == [first_entry.name, rival_entry.name, tail_entry.name]
    assert settled(offered.placed(active, scene, rival_b, render.Entry(record=_RivalB()))) == rival_entry

    settled(offered.moved(active, scene, tail_entry.name, Some(render.Toward.UP)))
    assert [held.entry.name for held in offered.owned(active, scene)] == [first_entry.name, tail_entry.name, rival_entry.name]
    settled(offered.moved(active, scene, tail_entry.name, NOTHING))
    assert [held.entry.name for held in offered.owned(active, scene)] == [first_entry.name, rival_entry.name, tail_entry.name]

    settled(offered.pointwise(active, first_entry))
    refused(offered.pointwise(active, tail_entry), Reason.OUTSIDE)

    second_tail = settled(offered.placed(active, scene, tail, render.Entry(record=_TailEffect())))
    settled(offered.removed(active, scene, tail_entry.name))
    assert scene.render.film_transparent is True
    settled(offered.removed(active, scene, second_tail.name))
    assert scene.render.film_transparent is False


def test_layer_stack_composited_solo_matte_and_edited_index_remapping() -> None:
    """`LayerStack.composited` enforces visibility, solo, and track-matte consumption; `edited` remaps layers, effects, and masks cleanly."""
    l0 = render.StackLayer(key="layer_1", name="Base", source=render.RenderPass(layer="ViewLayer"), effects=(render.Entry(record=_FirstEffect()), render.Entry(record=_RivalA())))
    l1 = render.StackLayer(key="layer_2", name="MatteSource", source=render.Adjustment())
    l2 = render.StackLayer(key="layer_3", name="MattedTop", source=render.Adjustment(), matte=True)
    l3 = render.StackLayer(key="layer_4", name="Hidden", source=render.Adjustment(), visible=False)
    stack = render.LayerStack(layers=(l0, l1, l2, l3))

    assert [layer.key for layer, _ in stack.composited()] == ["layer_1", "layer_3"]
    assert stack.composited()[1][1] == Some(l1)

    hidden_matte = render.LayerStack(layers=(l0, l1, replace(l2, visible=False)))
    assert [layer.key for layer, _ in hidden_matte.composited()] == ["layer_1", "layer_2"]

    solo_stack = render.LayerStack(layers=(l0, replace(l1, solo=True), l2))
    assert [layer.key for layer, _ in solo_stack.composited()] == ["layer_2"]
    assert next(stack.fresh()) == "layer_5"

    edited_stack, active_idx, order = settled(stack.edited(render.Edit.UP, render.LayerAt(layer=0), Ok))
    assert [layer.key for layer in edited_stack.layers[:2]] == ["layer_2", "layer_1"]
    assert active_idx == 1
    assert order[:2] == (Some(1), Some(0))

    dup_fx, _, _ = settled(stack.edited(render.Edit.DUPLICATE, render.EffectAt(layer=0, entry=0), Ok))
    assert len(dup_fx.layers[0].effects) == 3

    masked = settled(stack.masked(render.LayerAt(layer=0), 2))
    assert masked.layers[0].blend.masks == 2
    rm_mask, _, _ = settled(masked.edited(render.Edit.REMOVE, render.LayerMaskAt(layer=0, mask=0), Ok))
    assert rm_mask.layers[0].blend.masks == 1

    fx_masked = settled(stack.masked(render.EffectAt(layer=0, entry=0), 1))
    rm_fx_mask, _, _ = settled(fx_masked.edited(render.Edit.REMOVE, render.EffectMaskAt(layer=0, entry=0, mask=0), Ok))
    assert rm_fx_mask.layers[0].effects[0].blend.masks == 0
    refused(stack.layer(99), Reason.ABSENT)


def test_layer_stack_service_builds_reconciles_and_collects_stages(registered: Registered, scene: bpy.types.Scene) -> None:
    """`LayerStackExtension` creates, reads, writes, reconciles a live stack in the head compositor entry,."""
    offered, *_ = _offered_bundle()
    stacks = render.LayerStackExtension(rows=offered)
    active = registered((offered, stacks))
    service = settled(stacks.bound(active))

    tree = settled(service.made(scene, bpy.context))
    entry, head_tree = settled(service.head(scene))
    assert head_tree == tree
    assert entry == scene.compositor_effects[0]

    layer = render.StackLayer(key="layer_1", name="Main", source=render.RenderPass(layer=scene.view_layers[0].name), effects=(render.Entry(record=_FirstEffect()),))
    desired = render.LayerStack(layers=(layer,))
    settled(service.rebuilt(scene, tree, desired, bpy.context))
    assert settled(service.read(tree)) == desired


def test_recipes_recorded_captures_owned_entries_enables_and_values(registered: Registered, scene: bpy.types.Scene) -> None:
    """`recorded` captures owned stack entries, their `Enabled` flags."""
    offered, first, rival_a, *_ = _offered_bundle()
    active = registered((offered,))
    e1 = settled(offered.placed(active, scene, first, render.Entry(record=_FirstEffect())))
    e2 = settled(offered.placed(active, scene, rival_a, render.Entry(record=_RivalA(gain=2.5))))
    e1.enable_for_preview = False

    cap = settled(render.recorded(offered, active, scene))
    assert list(cap) == [e1.name, e2.name]
    assert cap[e1.name].enables == frozenset({render.Enabled.RENDER})
    assert cap[e2.name].enables == frozenset(render.Enabled)
    assert isinstance(cap[e2.name], render.Valued)
    assert cap[e2.name].structure == render.Entry(record=_RivalA(gain=2.5))
