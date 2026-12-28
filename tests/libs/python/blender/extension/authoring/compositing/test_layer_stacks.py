"""Effects, layers and masks edited by a script that owns a namespace and nothing else."""

from typing import Annotated

import bpy
import pytest

from rasm.blender_host.addons import Registered
from rasm.blender_host.plugin import BlendFile
from rasm.compositing.color.grading import Gain, LiftGammaGain, Linear, Strength
from rasm.compositing.effects.catalog import EffectCatalog, Phase, SceneEffects
from rasm.compositing.effects.color.posterize import gradient_map, GradientMap
from rasm.compositing.effects.color.primary import primary_grade, PrimaryGrade
from rasm.compositing.effects.declaration import CompositorEffect, Entry, PassThrough
from rasm.compositing.effects.entries import Toward
from rasm.compositing.effects.scene_settings import Holds
from rasm.compositing.operations.blending import Blend, BlendMask, MaskOperation
from rasm.compositing.operations.masks import MaskShape, TrackMatte
from rasm.compositing.panels.effect_commands import EffectCommands
from rasm.compositing.stacks.layers import Adjustment, LayerStack, RenderPass, StackLayer, StackPlace
from rasm.compositing.stacks.looks import Look
from rasm.compositing.stacks.recombination import LightGroup, LightGroups
from rasm.compositing.stacks.store import SceneStacks
from rasm.compositing.strips import StripEffects
from rasm.datablocks.animation.curves import numeric_value, sample
from rasm.datablocks.rna.values import parse_length
from rasm.datablocks.snapshots.records import Snapshot
from rasm.nodes.interfaces.sockets import Fixed
from rasm.nodes.settings.curves import ColorRamp, ColorStop
from rasm.records.faults import Reason
from rasm.render.compositor_effects import Enabled
from rasm.testing.outcomes import refused, settled

# --- [VALUES] ---------------------------------------------------------------------------

STUDIO = "studio"

# --- [FIXTURES] -------------------------------------------------------------------------


class _Glare(PassThrough, frozen=True, kw_only=True):
    """Pointwise effect in the first phase."""

    tint: Annotated[tuple[float, float, float, float], bpy.types.NodeSocketColor] = (0.5, 0.25, 0.1, 1.0)
    strength: Annotated[float, bpy.types.NodeSocketFloat] = 1.0


class _RivalA(PassThrough, frozen=True, kw_only=True):
    """Define the configurable member of a mutually exclusive phase."""

    gain: Annotated[float, Fixed] = 1.0


class _RivalB(PassThrough, frozen=True, kw_only=True):
    """Define the alternate member of a mutually exclusive phase."""


class _Tail(PassThrough, frozen=True, kw_only=True):
    """Define the trailing effect that holds scene settings."""


GLARE = CompositorEffect(_Glare, pointwise=True)
RIVALS = CompositorEffect(_RivalA, pointwise=True), CompositorEffect(_RivalB, pointwise=True)
TAIL = CompositorEffect(_Tail, holds=Holds(scene=Snapshot.of(bpy.types.Scene, {"render.use_compositing": True, "render.film_transparent": True})))
CATALOG = EffectCatalog(phases=(Phase(key="first", members=(GLARE,)), Phase(key="rivals", members=(RIVALS,)), Phase(key="last", members=(TAIL,))))


def _order(effects: SceneEffects | StripEffects) -> list[str]:
    return [held.effect.kind for held in effects.entries()]


# --- [TESTS] ----------------------------------------------------------------------------


def test_effects_run_in_order_and_hold_scene_settings_until_the_last_one_goes(scene: bpy.types.Scene) -> None:
    """Order effects, replace a rival in its place, and give the scene its settings back."""
    effects = SceneEffects(scene, CATALOG, STUDIO)
    scene.render.use_compositing, scene.render.film_transparent = True, False
    tail = settled(effects.place(Entry(_Tail())))
    assert scene.render.film_transparent is True
    glare = settled(effects.place(Entry(_Glare(tint=(0.75, 0.5, 0.125, 1.0)))))
    assert settled(glare.read()).record == _Glare(tint=(0.75, 0.5, 0.125, 1.0))
    settled(glare.enter({"tint": (0.25, 0.5, 0.75, 1.0)}))
    assert settled(glare.read()).record == _Glare(tint=(0.25, 0.5, 0.75, 1.0))

    scene.unit_settings.scale_length, scene.unit_settings.system = 0.5, "IMPERIAL"
    settled(glare.refresh())
    assert settled(parse_length(scene, "2 ft 6 in")) == pytest.approx(1.524)
    assert settled(glare.input("frame_meters").bind(lambda held: numeric_value(held, "value"))) == 0.5
    scene.unit_settings.system = "NONE"
    settled(glare.refresh())
    assert settled(parse_length(scene, " 3 / 2 ")) == 1.5
    assert settled(glare.input("frame_meters").bind(lambda held: numeric_value(held, "value"))) == 1.0

    settled(effects.place(Entry(_RivalA(), blend=Blend(opacity=0.5))))
    replaced = settled(effects.place(Entry(_RivalB())))
    assert _order(effects) == ["glare", "rival_b", "tail"]
    assert settled(replaced.read()).blend == Blend(opacity=0.5)

    settled(effects.move(tail.owner.name, Toward.UP))
    assert _order(effects) == ["glare", "tail", "rival_b"]
    settled(effects.move(tail.owner.name))
    assert _order(effects) == ["glare", "rival_b", "tail"]

    second = settled(effects.place(Entry(_Tail())))
    settled(effects.remove(tail.owner.name))
    assert scene.render.film_transparent is True
    settled(effects.remove(second.owner.name))
    assert scene.render.film_transparent is False


def test_a_rival_on_a_strip_leaves_its_place_and_blend_to_the_one_that_replaces_it(scene: bpy.types.Scene) -> None:
    """Swap one effect of a strip for its rival, between two others."""
    editor = scene.sequence_editor_create()
    strip = editor.strips.new_effect("Plate", "COLOR", 1, 1, length=24)
    effects = StripEffects(strip, CATALOG, STUDIO)
    for record in (_Tail(), _RivalA(), _Glare()):
        settled(effects.place(Entry(record, blend=Blend(opacity=0.5))))
    assert _order(effects) == ["glare", "rival_a", "tail"]
    replaced = settled(effects.place(Entry(_RivalB())))
    assert _order(effects) == ["glare", "rival_b", "tail"]
    assert settled(replaced.read()).blend == Blend(opacity=0.5)


def test_a_key_stays_with_its_layer_effect_and_mask_through_every_edit() -> None:
    """Resolve solo and mattes, and find everything by its key after a move, a copy and a removal."""
    base = StackLayer("Base", RenderPass(layer="ViewLayer"), (Entry(_Glare()), Entry(_RivalA())))
    stack = LayerStack((base, StackLayer("Matte"), StackLayer("Matted", matte=TrackMatte()), StackLayer("Masked", blend=Blend(masks=(BlendMask(), BlendMask())))))
    assert [layer.key for layer in stack.layers] == ["layer_1", "layer_2", "layer_3", "layer_4"]
    assert [layer.name for layer in stack.composited()] == ["Base", "Matted", "Masked"]
    assert [layer.name for layer in stack.changed("layer_2", lambda layer: StackLayer(layer.name, solo=True, key=layer.key)).composited()] == ["Matte"]

    glare = StackPlace("layer_1", "glare_1")
    moved = settled(settled(stack.moved(StackPlace("layer_1"), 3)).moved(glare, 0, layer="layer_4"))
    assert [layer.key for layer in moved.layers] == ["layer_2", "layer_3", "layer_4", "layer_1"]
    assert moved.effects["glare_1"] == (moved.layers[2], stack.effects["glare_1"][1])

    copied, pairs = settled(stack.duplicated(StackPlace("layer_1")))
    assert [layer.key for layer in copied.layers] == ["layer_1", "layer_5", "layer_2", "layer_3", "layer_4"]
    assert pairs[glare] == StackPlace("layer_5", "glare_2")

    mask = StackPlace("layer_4", mask="mask_1")
    assert [held.key for held in settled(settled(stack.removed(mask)).added(StackPlace("layer_4"), BlendMask())).layers[3].blend.masks] == ["mask_2", "mask_1"]
    refused(stack.layer("layer_9"), Reason.ABSENT)
    refused(stack.removed(StackPlace("layer_1", "glare_9")), Reason.ABSENT)


def test_a_light_group_keeps_its_gain_when_the_scene_gains_or_loses_another() -> None:
    """Follow the light groups of a view layer by name."""
    held = LightGroups(groups=(LightGroup(name="Key", tint=(0.5, 0.25, 0.125)), LightGroup(name="Rim")))
    assert {group.name: group.tint for group in held.synced(("Fill", "Key")).groups} == {"Fill": LightGroup(name="Fill").tint, "Key": (0.5, 0.25, 0.125)}


def test_twelve_layers_keep_values_and_keyframes_through_edits_undo_and_a_reopened_file(scene: bpy.types.Scene, blend_file: BlendFile) -> None:
    """Move, copy and remove a layer whose glare is keyed over 240 frames, beside a grade under a mask."""
    scene.frame_start, scene.frame_end = 1, 240
    mask = BlendMask(operation=MaskOperation.SUBTRACT, shape=MaskShape(feather=0.125))
    layers = (
        StackLayer("Glare", Adjustment(), (Entry(_Glare(tint=(1.0, 0.5, 0.25, 1.0))),)),
        *(StackLayer(f"Grade {index}", Adjustment(), (Entry(_RivalA()),)) for index in range(10)),
        StackLayer("Masked", Adjustment(), (Entry(_RivalA(), blend=Blend(opacity=0.25, masks=(mask,))),)),
    )
    stacks = SceneStacks(SceneEffects(scene, CATALOG, STUDIO))
    stack = settled(stacks.add(LayerStack(layers)))
    strength = settled(stack.effect("glare_1").bind(lambda glare: glare.input(lambda entry: entry.record.strength)))
    for frame, value in ((1, 0.0), (240, 2.0)):
        strength.value = value
        assert strength.keyframe_insert("value", frame=frame)
    scene.frame_set(scene.frame_end)

    settled(stack.change(lambda held: held.moved(StackPlace("layer_1"), 11)))
    copy = settled(stack.duplicate(StackPlace("layer_1")))
    settled(stack.change(lambda held: held.removed(StackPlace("layer_1"))))
    edited = settled(stack.read())
    assert [layer.name for layer in edited.layers] == [*(f"Grade {index}" for index in range(10)), "Masked", "Glare"]
    assert edited.layers[-1].key == copy.layer
    assert edited.layers[-1].effects[0].record.tint == (1.0, 0.5, 0.25, 1.0)
    assert edited.layers[-2].effects[0].blend == Blend(opacity=0.25, masks=(BlendMask(operation=MaskOperation.SUBTRACT, shape=MaskShape(feather=0.125), key="mask_1"),))

    def kept(found: bpy.types.Scene) -> None:
        held = settled(SceneStacks(SceneEffects(found, CATALOG, STUDIO)).find())
        assert settled(held.read()) == edited
        keyed = settled(held.effect(edited.layers[-1].effects[0].key).bind(lambda glare: glare.input(lambda entry: entry.record.strength)))
        assert settled(sample(keyed, "value", (1.0, 240.0))).tolist() == [0.0, 2.0]

    assert bpy.ops.ed.undo_push(message="Before clear") == {"FINISHED"}
    settled(stack.write(LayerStack()))
    assert bpy.ops.ed.undo_push(message="Cleared") == {"FINISHED"}
    assert bpy.ops.ed.undo() == {"FINISHED"}
    assert bpy.context.scene is not None
    kept(bpy.context.scene)
    kept(blend_file.reload())


def test_a_stack_keeps_its_values_while_another_one_runs(scene: bpy.types.Scene) -> None:
    """Read a view layer, run a second stack in place of the first, and go back."""
    stacks = SceneStacks(SceneEffects(scene, CATALOG, STUDIO))
    rendered = RenderPass(layer=scene.view_layers[0].name)
    first = settled(stacks.add(LayerStack((StackLayer("Main", rendered, (Entry(_Glare()),)),))))
    source = next(node for node in settled(first.tree).nodes if isinstance(node, bpy.types.CompositorNodeRLayers))
    assert (source.scene, source.layer) == (scene, rendered.layer)
    settled(settled(first.effect("glare_1")).enter({"tint": (0.75, 0.5, 0.125, 1.0)}))
    before = settled(first.read())

    second = settled(stacks.add())
    assert settled(stacks.find()) == second
    settled(stacks.switch(first.owner.name))
    assert settled(stacks.find()) == first
    assert settled(first.read()) == before
    assert before.layers[0].effects[0].record.tint == (0.75, 0.5, 0.125, 1.0)


def test_recipes_change_what_they_name_and_leave_what_is_locked(scene: bpy.types.Scene) -> None:
    """Apply sparse recipe edits while preserving locked entries and flags."""
    effects = SceneEffects(scene, CATALOG, STUDIO)
    glare, rival = (settled(effects.place(Entry(record))).owner for record in (_Glare(), _RivalA(gain=2.5)))
    assert isinstance(glare, bpy.types.SceneCompositorEffect)
    glare.enable_for_preview = False
    held = settled(effects.read())
    assert [(name, entry.enables) for name, entry in held.items()] == [(glare.name, frozenset({Enabled.RENDER})), (rival.name, frozenset(Enabled))]
    assert held[rival.name].record == _RivalA(gain=2.5)

    scene.compositor_effects.active = glare
    recipe = {rival.name: Entry(_RivalA(gain=4.0), enables=frozenset()), glare.name: Entry(_Glare(strength=3.0), enables=frozenset(Enabled))}
    settled(effects.write(recipe, locks={glare.name: frozenset({""}), rival.name: frozenset({Enabled.PREVIEW.descriptor.path})}))

    result = settled(effects.read())
    assert list(result) == [glare.name, rival.name]
    assert result[glare.name] == held[glare.name]
    assert (result[rival.name].record, result[rival.name].enables) == (_RivalA(gain=4.0), frozenset({Enabled.PREVIEW}))
    assert scene.compositor_effects.active == glare


def test_a_change_of_working_space_converts_light_and_keeps_amounts_and_display_colors(registered: Registered, scene: bpy.types.Scene, blend_file: BlendFile) -> None:
    """Change the space of a reopened file whose effect and layer hold a drawn ramp, a gain on scene light and the same gain on log values."""
    catalog = EffectCatalog(phases=(Phase(key="grade", members=(primary_grade,)), Phase(key="finish", members=(gradient_map,))))
    commands, wheel = EffectCommands(catalog=catalog), (1.1, 1.0, 0.9)
    addon = registered((commands,))
    drawn = ColorRamp(stops=(ColorStop(position=0.0, color=(0.25, 0.0, 0.0)), ColorStop(position=1.0, color=(1.0, 0.75, 0.5))))
    grade = PrimaryGrade(linear=Linear(gain=Gain(color=wheel)), lift_gamma_gain=LiftGammaGain(gain=Strength(color=wheel)))
    placed = commands.on(addon, scene)
    settled(placed.place(Entry(grade)))
    settled(settled(placed.place(Entry(GradientMap()))).enter({"gradient": drawn}))
    settled(SceneStacks(placed).add(LayerStack((StackLayer("Print", Adjustment(), (Entry(grade), Entry(GradientMap(gradient=drawn)))),))))

    found = blend_file.reload()
    effects = commands.on(addon, found)
    stack = settled(SceneStacks(effects).find())
    saved = Look.of(settled(stack.read()))
    assert bpy.ops.wm.set_working_color_space(working_space="ACEScg") == {"FINISHED"}
    found.update_tag()
    found.view_layers[0].update()

    layered = settled(stack.read())
    for graded, mapped in (tuple(entry.record for entry in settled(effects.read()).values()), tuple(entry.record for entry in layered.layers[0].effects)):
        assert graded.linear.gain.color == pytest.approx((1.0566, 1.0057, 0.9151), abs=1e-3)
        assert graded.lift_gamma_gain.gain.color == pytest.approx(wheel)
        assert mapped == GradientMap(gradient=drawn)
    assert settled(saved.matches(layered))
