"""Effects, layers and masks edited by a script that owns a namespace and nothing else."""

from typing import Annotated

import bpy
from bpy_extras import anim_utils
import pytest

from rasm.blender_host.addons import Registered
from rasm.blender_host.plugin import BlendFile
from rasm.compositing.color.grading import Gain, LiftGammaGain, Linear, Strength
from rasm.compositing.effects.camera.lens import Defocus, defocus
from rasm.compositing.effects.catalog import EffectCatalog, Phase, SceneEffects
from rasm.compositing.effects.color.display import view_transform, ViewTransform
from rasm.compositing.effects.color.dither import Dither, dither
from rasm.compositing.effects.color.posterize import gradient_map, GradientMap
from rasm.compositing.effects.color.primary import primary_grade, PrimaryGrade
from rasm.compositing.effects.declaration import CompositorEffect, Entry, PassThrough
from rasm.compositing.effects.entries import Toward
from rasm.compositing.operations.blending import Blend, BlendMask, MaskOperation
from rasm.compositing.operations.masks import MaskShape, TrackMatte
from rasm.compositing.panels.effect_commands import EffectCommands
from rasm.compositing.stacks.layers import Adjustment, LayerStack, StackLayer, StackPlace
from rasm.compositing.stacks.looks import Look
from rasm.compositing.stacks.recombination import LightGroup, LightGroups
from rasm.compositing.stacks.store import SceneStacks
from rasm.compositing.strips import StripEffects
from rasm.datablocks.animation.curves import sample
from rasm.image_data.color import display_view
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.interfaces.sockets import Fixed
from rasm.nodes.settings.curves import ColorRamp, ColorStop
from rasm.records.faults import Reason
from rasm.render.compositor_effects import Enabled
from rasm.testing.outcomes import refused, settled

# --- [VALUES] ---------------------------------------------------------------------------

STUDIO = "studio"

# --- [FIXTURES] -------------------------------------------------------------------------


class _Glare(PassThrough, frozen=True, kw_only=True):
    """Pointwise effect on scene light."""

    tint: Annotated[tuple[float, float, float, float], bpy.types.NodeSocketColor] = (0.5, 0.25, 0.1, 1.0)
    strength: Annotated[float, bpy.types.NodeSocketFloat] = 1.0


class _RivalA(PassThrough, frozen=True, kw_only=True):
    """Effect that forms the picture, where one does at a time."""

    gain: Annotated[float, Fixed] = 1.0


class _RivalB(PassThrough, frozen=True, kw_only=True):
    """Other effect that forms the picture."""


class _Tail(PassThrough, frozen=True, kw_only=True):
    """Effect on the formed picture."""


RIVALS: tuple[CompositorEffect, CompositorEffect] = CompositorEffect(_RivalA, pointwise=True), CompositorEffect(_RivalB, pointwise=True)
CATALOG = EffectCatalog(
    phases=(Phase(key="first", members=(CompositorEffect(_Glare, pointwise=True),)), Phase(key="rivals", members=(RIVALS,)), Phase(key="last", members=(CompositorEffect(_Tail),))), closing=RIVALS[0]
)


def _order(effects: SceneEffects | StripEffects) -> list[str]:
    return [held.effect.kind for held in effects.entries()]


# --- [TESTS] ----------------------------------------------------------------------------

# --- [EFFECTS]


def test_effects_keep_scene_light_ahead_of_the_formed_picture(scene: bpy.types.Scene) -> None:
    """Effects added out of order run in the order of the catalog. One on the formed picture moves freely, and none on scene light gets behind it."""
    effects = SceneEffects(scene, CATALOG, STUDIO)
    tail, rival, _ = (settled(effects.place(Entry(record))).owner.name for record in (_Tail(), _RivalA(), _Glare()))
    settled(effects.move(tail, Toward.UP))
    assert _order(effects) == ["glare", "tail", "rival_a"]
    settled(effects.move(tail))
    refused(effects.move(rival, Toward.UP), Reason.OUTSIDE)
    assert _order(effects) == ["glare", "rival_a", "tail"]


def test_a_rival_takes_the_place_the_blend_and_the_keyframes_of_the_one_before(scene: bpy.types.Scene) -> None:
    """Trying another tone mapper keeps the finishing around it. Once it is removed, an effect of its name finds no keyframe left."""

    def keyed() -> list[str]:
        data = scene.animation_data
        bag = None if data is None else anim_utils.animdata_get_channelbag_for_assigned_slot(data)
        return [] if bag is None else [curve.data_path for curve in bag.fcurves]

    effects, share = SceneEffects(scene, CATALOG, STUDIO), item_key(Entry.blend, Blend.opacity)
    for record in (_Glare(), _Tail()):
        settled(effects.place(Entry(record)))
    first = settled(effects.place(Entry(_RivalA(), blend=Blend(opacity=0.5))))
    assert settled(first.input(share)).keyframe_insert("value", frame=1)
    second = settled(effects.place(Entry(_RivalB())))
    opacity = settled(second.input(share))
    assert _order(effects) == ["glare", "rival_b", "tail"]
    assert settled(second.read()).blend == Blend(opacity=0.5)
    assert settled(sample(opacity, "value", (1.0,))).tolist() == [0.5]
    assert keyed() == [opacity.path_from_id("value")]
    settled(effects.remove(second.owner.name))
    settled(effects.place(Entry(_RivalB())))
    assert keyed() == []


def test_a_rival_on_a_strip_takes_the_place_and_the_blend_of_the_one_before(scene: bpy.types.Scene) -> None:
    """Swap one of three effects of a strip, added out of order."""
    strip = scene.sequence_editor_create().strips.new_effect("Plate", "COLOR", 1, 1, length=24)
    effects = StripEffects(strip, CATALOG, STUDIO)
    for record in (_Tail(), _RivalA(), _Glare()):
        settled(effects.place(Entry(record, blend=Blend(opacity=0.5))))
    replaced = settled(effects.place(Entry(_RivalB())))
    assert _order(effects) == ["glare", "rival_b", "tail"]
    assert settled(replaced.read()).blend == Blend(opacity=0.5)


def test_what_an_effect_does_in_place_of_blender_returns_with_the_last_of_them(camera_scene: bpy.types.Scene) -> None:
    """The view, the dither and the depth of field an artist set are off while effects do their work, and come back once none does."""
    camera = camera_scene.camera
    assert camera is not None
    assert isinstance(camera.data, bpy.types.Camera)
    focus, view, render = camera.data.dof, camera_scene.view_settings, camera_scene.render
    view.exposure, render.dither_intensity, focus.use_dof = 1.25, 0.75, True

    def held() -> tuple[str, float, float, bool]:
        return view.view_transform, view.exposure, render.dither_intensity, focus.use_dof

    before = held()
    effects = SceneEffects(camera_scene, EffectCatalog(phases=(Phase(key="own", members=(defocus, view_transform, dither)),)), STUDIO)
    records = Defocus(), ViewTransform(display_view=display_view(camera_scene)), Dither(), Dither()
    first, *rest = (settled(effects.place(Entry(record))).owner.name for record in reversed(records))
    settled(effects.remove(first))
    assert held() == ("Raw", 0.0, 0.0, False)
    for name in rest:
        settled(effects.remove(name))
    assert held() == before


def test_a_mask_reaches_another_scene_with_its_keyframes(scene: bpy.types.Scene) -> None:
    """Copy a keyed mask onto an effect of a second scene that has one already, then the whole effect onto a strip there."""
    source = settled(SceneEffects(scene, CATALOG, STUDIO).place(Entry(_Glare(), blend=Blend(masks=(BlendMask(shape=MaskShape(size=(0.3, 0.2))),)))))
    inverted = settled(source.input(lambda entry: entry.blend.masks[0].invert))
    for frame, value in ((1, False), (24, True)):
        inverted.value = value
        assert inverted.keyframe_insert("value", frame=frame)
    second = bpy.data.scenes.new("Second")
    target = settled(SceneEffects(second, CATALOG, STUDIO).place(Entry(_RivalA(), blend=Blend(masks=(BlendMask(),)))))
    assert settled(target.copy_mask(source, "mask_1")) == "mask_2"
    blend = settled(target.read()).blend
    assert blend is not None
    assert [mask.shape.size for mask in blend.masks] == [pytest.approx(MaskShape().size), pytest.approx((0.3, 0.2))]
    assert settled(sample(settled(target.input(lambda entry: entry.blend.masks[1].invert)), "value", (1.0, 24.0))).tolist() == [0.0, 1.0]

    strip = second.sequence_editor_create().strips.new_effect("Plate", "COLOR", 1, 1, length=24)
    copy = settled(StripEffects(strip, CATALOG, STUDIO).duplicate(source))
    assert settled(sample(settled(copy.input(lambda entry: entry.blend.masks[0].invert)), "value", (1.0, 24.0))).tolist() == [0.0, 1.0]


def test_a_strip_effect_follows_the_pixels_of_its_scene(registered: Registered, scene: bpy.types.Scene) -> None:
    """Change the pixel aspect under an effect on a strip, which measures its frame by it."""
    commands = EffectCommands(catalog=CATALOG)
    addon = registered((commands,))
    strip = scene.sequence_editor_create().strips.new_effect("Plate", "COLOR", 1, 1, length=24)
    held = settled(StripEffects(strip, CATALOG, addon.manifest.id).place(Entry(_Glare())))
    scene.render.pixel_aspect_x = 2.0
    scene.update_tag()
    scene.view_layers[0].update()
    assert settled(held.input("frame_aspect")).value == pytest.approx(2.0)


def test_a_recipe_changes_what_it_names_and_leaves_what_is_locked(scene: bpy.types.Scene) -> None:
    """A locked effect stays whole, and beside a locked flag the rest of an effect follows the recipe."""
    effects = SceneEffects(scene, CATALOG, STUDIO)
    glare, rival = (settled(effects.place(Entry(record))).owner.name for record in (_Glare(), _RivalA(gain=2.5)))
    before = settled(effects.read())
    recipe = {rival: Entry(_RivalA(gain=4.0), enables=frozenset()), glare: Entry(_Glare(strength=3.0), enables=frozenset())}
    settled(effects.write(recipe, locks={glare: frozenset({""}), rival: frozenset({Enabled.PREVIEW.descriptor.path})}))
    after = settled(effects.read())
    assert list(after) == [glare, rival]
    assert after[glare] == before[glare]
    assert (after[rival].record, after[rival].enables) == (_RivalA(gain=4.0), frozenset({Enabled.PREVIEW}))


# --- [LAYERS]


def test_a_key_stays_with_its_layer_effect_and_mask() -> None:
    """Resolve solo and mattes, and find an effect in another layer and what is left of two masks under the keys they had."""
    base = StackLayer("Base", Adjustment(), (Entry(_Glare()), Entry(_RivalA())))
    stack = LayerStack((base, StackLayer("Matte"), StackLayer("Matted", matte=TrackMatte()), StackLayer("Masked", blend=Blend(masks=(BlendMask(), BlendMask())))))
    assert [layer.name for layer in stack.composited()] == ["Base", "Matted", "Masked"]
    assert [layer.name for layer in stack.changed("layer_2", lambda layer: StackLayer(layer.name, solo=True, key=layer.key)).composited()] == ["Matte"]
    moved = settled(stack.moved(StackPlace("layer_1", "glare_1"), 0, layer="layer_4"))
    assert moved.effects["glare_1"] == (moved.layers[3], stack.effects["glare_1"][1])
    masked = settled(settled(stack.removed(StackPlace("layer_4", mask="mask_1"))).added(StackPlace("layer_4"), BlendMask()))
    assert [mask.key for mask in masked.layers[3].blend.masks] == ["mask_2", "mask_1"]
    refused(stack.layer("layer_9"), Reason.ABSENT)
    refused(stack.removed(StackPlace("layer_1", "glare_9")), Reason.ABSENT)


def test_a_light_group_keeps_its_tint_as_others_come_go_and_change_their_name() -> None:
    """Follow the light groups of a view layer by name, one new name in the place of a lost one being the same group."""
    held = LightGroups(groups=(LightGroup(name="Key", tint=(0.5, 0.25, 0.125)), LightGroup(name="Rim", gain=2.0)))
    assert [(group.name, group.tint, group.gain) for group in held.synced(("Fill", "Key")).groups] == [("Fill", (1.0, 1.0, 1.0), 0.0), ("Key", (0.5, 0.25, 0.125), 0.0)]
    assert [(group.name, group.gain) for group in held.synced(("Key", "Edge")).groups] == [("Key", 0.0), ("Edge", 2.0)]


def test_a_copied_scene_has_layers_of_its_own(registered: Registered, scene: bpy.types.Scene) -> None:
    """Edit the stack of a scene Blender copied, then bring a keyed layer over from the first one."""
    commands = EffectCommands(catalog=CATALOG)
    addon = registered((commands,))
    first = settled(SceneStacks(commands.on(addon, scene)).add(LayerStack((StackLayer("Base", Adjustment(), (Entry(_Glare()),)),))))
    strength = settled(first.effect("glare_1").bind(lambda glare: glare.input(lambda entry: entry.record.strength)))
    for frame, value in ((1, 0.0), (24, 2.0)):
        strength.value = value
        assert strength.keyframe_insert("value", frame=frame)
    second = scene.copy()
    assert isinstance(second, bpy.types.Scene)
    stacks = SceneStacks(commands.on(addon, second))
    settled(stacks.repair())
    copy = settled(stacks.find())
    settled(copy.write(LayerStack()))
    assert [layer.name for layer in settled(first.read()).layers] == ["Base"]
    place = settled(copy.duplicate(StackPlace("layer_1"), source=first))
    keyed = settled(copy.effect(settled(copy.read()).layers[0].effects[0].key).bind(lambda glare: glare.input(lambda entry: entry.record.strength)))
    assert place == StackPlace("layer_1")
    assert settled(sample(keyed, "value", (1.0, 24.0))).tolist() == [0.0, 2.0]


def test_twelve_layers_keep_values_and_keyframes_through_edits_undo_and_a_reopened_file(scene: bpy.types.Scene, blend_file: BlendFile) -> None:
    """Move, copy and remove a layer whose glare is keyed over 240 frames, beside a grade under a mask."""
    scene.frame_start, scene.frame_end = 1, 240
    mask = BlendMask(operation=MaskOperation.SUBTRACT, shape=MaskShape(feather=0.125))
    layers = (
        StackLayer("Glare", Adjustment(), (Entry(_Glare(tint=(1.0, 0.5, 0.25, 1.0))),)),
        *(StackLayer(f"Grade {index}", Adjustment(), (Entry(_RivalA()),)) for index in range(10)),
        StackLayer("Masked", Adjustment(), (Entry(_RivalA(), blend=Blend(opacity=0.25, masks=(mask,))),)),
    )
    stack = settled(SceneStacks(SceneEffects(scene, CATALOG, STUDIO)).add(LayerStack(layers)))
    strength = settled(stack.effect("glare_1").bind(lambda glare: glare.input("strength")))
    for frame, value in ((1, 0.0), (240, 2.0)):
        strength.value = value
        assert strength.keyframe_insert("value", frame=frame)
    scene.frame_set(scene.frame_end)

    settled(stack.change(lambda held: held.moved(StackPlace("layer_1"), 11)))
    copy = settled(stack.duplicate(StackPlace("layer_1")))
    settled(stack.change(lambda held: held.removed(StackPlace("layer_1"))))
    edited = settled(stack.read())
    masked, glare = edited.layers[-2:]
    assert [layer.name for layer in edited.layers] == [*(f"Grade {index}" for index in range(10)), "Masked", "Glare"]
    assert (glare.key, glare.effects[0].record) == (copy.layer, _Glare(tint=(1.0, 0.5, 0.25, 1.0), strength=2.0))
    assert masked.effects[0].blend == Blend(opacity=0.25, masks=(BlendMask(operation=MaskOperation.SUBTRACT, shape=MaskShape(feather=0.125), key="mask_1"),))

    def kept(found: bpy.types.Scene) -> None:
        held = settled(SceneStacks(SceneEffects(found, CATALOG, STUDIO)).find())
        assert settled(held.read()) == edited
        keyed = settled(held.effect(glare.effects[0].key).bind(lambda copied: copied.input("strength")))
        assert settled(sample(keyed, "value", (1.0, 240.0))).tolist() == [0.0, 2.0]

    assert bpy.ops.ed.undo_push(message="Before clear") == {"FINISHED"}
    settled(stack.write(LayerStack()))
    assert bpy.ops.ed.undo_push(message="Cleared") == {"FINISHED"}
    assert bpy.ops.ed.undo() == {"FINISHED"}
    assert bpy.context.scene is not None
    kept(bpy.context.scene)
    kept(blend_file.reload())


# --- [WORKING_SPACE]


def test_the_keyframes_of_a_color_follow_a_change_of_working_space(registered: Registered, scene: bpy.types.Scene) -> None:
    """Key one channel of a tint. After the change each channel has a key at both frames, and the light is the same."""
    commands = EffectCommands(catalog=CATALOG)
    addon = registered((commands,))
    tint = settled(settled(commands.on(addon, scene).place(Entry(_Glare(tint=(1.0, 0.0, 0.0, 1.0))))).input(lambda entry: entry.record.tint))
    for frame, value in ((1, 1.0), (24, 0.5)):
        tint.value[0] = value
        assert tint.keyframe_insert("value", index=0, frame=frame)
    scene.view_layers[0].update()
    assert bpy.ops.wm.set_working_color_space(working_space="ACEScg") == {"FINISHED"}
    scene.update_tag()
    scene.view_layers[0].update()
    rows = settled(sample(tint, "value", (1.0, 24.0)))
    assert rows[0, :3] == pytest.approx((0.6131, 0.0702, 0.0206), abs=1e-3)
    assert rows[1, :3] == pytest.approx(rows[0, :3] / 2.0, abs=1e-4)
    assert rows[:, 3].tolist() == [1.0, 1.0]


def test_a_change_of_working_space_converts_light_and_keeps_amounts_and_display_colors(registered: Registered, scene: bpy.types.Scene, blend_file: BlendFile) -> None:
    """Change the space of a reopened file whose effect and layer hold a drawn ramp, a gain on scene light and the same gain on log values."""
    commands, wheel = EffectCommands(catalog=EffectCatalog(phases=(Phase(key="grade", members=(primary_grade, gradient_map)),))), (1.1, 1.0, 0.9)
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
        assert isinstance(graded, PrimaryGrade)
        assert graded.linear.gain.color == pytest.approx((1.0566, 1.0057, 0.9151), abs=1e-3)
        assert graded.lift_gamma_gain.gain.color == pytest.approx(wheel)
        assert mapped == GradientMap(gradient=drawn)
    assert settled(saved.matches(layered))
