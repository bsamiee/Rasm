"""Effects, layers and masks edited by a script that owns a namespace and nothing else."""

from typing import Annotated

import bpy
from expression import NOTHING, Some
from msgspec.structs import replace
import pytest

from rasm.blender_host.addons import Registered
from rasm.blender_host.plugin import BlendFile
from rasm.blender_host.scenes import assign
from rasm.compositing.effects.camera.lens import Defocus, defocus
from rasm.compositing.effects.catalog import EffectCatalog, Phase, SceneEffects
from rasm.compositing.effects.color.display import formed_view, view_transform, ViewTransform
from rasm.compositing.effects.color.dither import Dither, dither
from rasm.compositing.effects.color.posterize import gradient_map, GradientMap
from rasm.compositing.effects.color.primary import Gain, LiftGammaGain, Linear, primary_grade, PrimaryGrade, Strength
from rasm.compositing.effects.declaration import CompositorEffect, Entry, PassThrough
from rasm.compositing.effects.entries import Toward
from rasm.compositing.effects.filters.detail import Denoise, denoise
from rasm.compositing.effects.locks import ENTRY_LOCKS
from rasm.compositing.operations.blending import Blend, BlendMask, MaskOperation
from rasm.compositing.operations.masks import MaskShape, TrackMatte
from rasm.compositing.panels.effect_commands import EffectCommands
from rasm.compositing.stacks.layers import Adjustment, LayerStack, RenderPass, StackLayer, StackPlace
from rasm.compositing.stacks.looks import Look
from rasm.compositing.stacks.store import SceneStacks
from rasm.datablocks.animation import animated_paths, sample
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.values import parse_length
from rasm.datablocks.rna.writes import write
from rasm.image_data.color import display_view
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.interfaces.sockets import Fixed
from rasm.nodes.settings.curves import ColorRamp, ColorStop
from rasm.records.faults import Reason
from rasm.render.compositor_effects import Enabled
from rasm.testing.outcomes import refused, settled

# --- [TYPES] ----------------------------------------------------------------------------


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


# --- [VALUES] ---------------------------------------------------------------------------

STUDIO = "studio"

RIVALS: tuple[CompositorEffect, CompositorEffect] = CompositorEffect(_RivalA, pointwise=True), CompositorEffect(_RivalB, pointwise=True)

CATALOG = EffectCatalog(
    phases=(Phase(key="first", members=(CompositorEffect(_Glare, pointwise=True),)), Phase(key="rivals", members=(RIVALS,)), Phase(key="last", members=(CompositorEffect(_Tail),))), closing=RIVALS[0]
)

# --- [OPERATIONS] -----------------------------------------------------------------------


def _order(effects: SceneEffects) -> list[str]:
    return [held.effect.kind for held in effects.entries()]


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def effects(scene: bpy.types.Scene) -> SceneEffects:
    """Use the same studio catalog for individual effects and layer stacks."""
    return SceneEffects(scene, CATALOG, STUDIO)


# --- [TESTS] ----------------------------------------------------------------------------

# --- [EFFECTS]


def test_effects_keep_scene_light_ahead_of_the_formed_picture(effects: SceneEffects) -> None:
    """Effects added out of order run in the order of the catalog. One on the formed picture moves freely, and none on scene light gets behind it."""
    tail, rival, _ = (settled(effects.place(Entry(record))).owner.name for record in (_Tail(), _RivalA(), _Glare()))
    settled(effects.move(tail, Toward.UP))
    assert _order(effects) == ["glare", "tail", "rival_a"]
    settled(effects.move(tail))
    refused(effects.move(rival, Toward.UP), Reason.OUTSIDE)
    assert _order(effects) == ["glare", "rival_a", "tail"]


def test_a_rival_takes_the_place_the_blend_and_the_keyframes_of_the_one_before(effects: SceneEffects) -> None:
    """Trying another tone mapper keeps the finishing around it. Once it is removed, an effect of its name finds no keyframe left."""
    share = item_key(Entry.blend, Blend.opacity)
    settled(effects.place(Entry(_Glare())))
    tail = settled(effects.place(Entry(_Tail())))
    first = settled(effects.place(Entry(_RivalA(), blend=Blend(opacity=0.5))))
    assert settled(first.input(share)).keyframe_insert("value", frame=1)
    second = settled(effects.place(Entry(_RivalB())))
    opacity = settled(second.input(share))
    assert _order(effects) == ["glare", "rival_b", "tail"]
    assert settled(second.read()).blend == Blend(opacity=0.5)
    assert settled(sample(opacity, "value", (1.0,))).tolist() == [0.5]
    assert settled(animated_paths(effects.scene)) == (opacity.path_from_id("value"),)
    refused(effects.remove(second.owner.name), BlenderReason.REFUSED)
    settled(effects.clear((tail.owner.name, second.owner.name)))
    settled(effects.place(Entry(_RivalB())))
    assert settled(animated_paths(effects.scene)) == ()


def test_what_an_effect_does_in_place_of_blender_returns_with_the_last_of_them(registered: Registered, camera_scene: bpy.types.Scene) -> None:
    """The view, the dither, the denoiser and the depth of field an artist set are off while effects do their work, and come back once none does."""
    camera, addon = camera_scene.camera, registered(())
    assert camera is not None
    assert isinstance(camera.data, bpy.types.Camera)
    focus, view, render = camera.data.dof, camera_scene.view_settings, camera_scene.render
    assign(render, engine="CYCLES")
    assign(camera_scene.path_resolve("cycles"), use_denoising=True)
    view.exposure, render.dither_intensity, focus.use_dof = 1.25, 0.75, True

    def held() -> tuple[str, float, float, bool, object]:
        return view.view_transform, view.exposure, render.dither_intensity, focus.use_dof, camera_scene.path_resolve("cycles.use_denoising")

    before, formed = held(), display_view(camera_scene)
    assert settled(formed_view(addon, camera_scene)) == NOTHING
    effects = SceneEffects(camera_scene, EffectCatalog(phases=(Phase(key="own", members=(denoise, defocus, view_transform, dither)),)), addon.manifest.id)
    records = Denoise(), Defocus(), ViewTransform(display_view=formed), Dither(), Dither()
    first, *rest = (settled(effects.place(Entry(record))).owner.name for record in reversed(records))
    settled(effects.remove(first))
    assert held() == ("Raw", 0.0, 0.0, False, False)
    assert settled(formed_view(addon, camera_scene)) == Some(formed)
    for name in rest:
        settled(effects.remove(name))
    assert held() == before


def test_lengths_follow_the_units_of_the_scene(effects: SceneEffects) -> None:
    """A typed length and the size of a frame unit in meters, in feet at half scale and then without units."""
    placed = settled(effects.place(Entry(_Glare())))
    units = effects.scene.unit_settings
    units.scale_length = 0.5
    for system, typed, length, meters in (("IMPERIAL", "2 ft 6 in", 1.524, 0.5), ("NONE", " 3 / 2 ", 1.5, 1.0)):
        assign(units, system=system)
        settled(placed.refresh())
        assert settled(parse_length(effects.scene, typed)) == pytest.approx(length)
        assert settled(placed.input("frame_meters").bind(lambda held: sample(held, "value"))) == [meters]


def test_a_recipe_changes_what_it_names_and_leaves_what_is_locked(effects: SceneEffects) -> None:
    """A locked effect stays whole and active, and beside a locked flag the rest of an effect follows the recipe."""
    owners = effects.scene.compositor_effects
    glare, rival = (settled(effects.place(Entry(record))).owner.name for record in (_Glare(), _RivalA(gain=2.5)))
    owners[glare].enable_for_preview = False
    before = settled(effects.read())
    assert [(name, entry.enables) for name, entry in before.items()] == [(glare, {Enabled.RENDER}), (rival, set(Enabled))]
    assert before[rival].record == _RivalA(gain=2.5)
    owners.active = owners[glare]
    recipe = {rival: Entry(_RivalA(gain=4.0), enables=frozenset()), glare: Entry(_Glare(strength=3.0), enables=frozenset(Enabled))}
    settled(effects.write(recipe, locks={glare: frozenset({""}), rival: frozenset({Enabled.PREVIEW.descriptor.path})}))
    after = settled(effects.read())
    assert list(after) == [glare, rival]
    assert after[glare] == before[glare]
    assert (after[rival].record, after[rival].enables) == (_RivalA(gain=4.0), {Enabled.PREVIEW})
    assert owners.active == owners[glare]


def test_unlocking_an_effect_of_a_reopened_file_leaves_its_inputs_locked(registered: Registered, scene: bpy.types.Scene, blend_file: BlendFile) -> None:
    """Take the lock off a whole effect, one input of which was locked before it."""
    addon = registered(())
    store = ENTRY_LOCKS.stored(addon)
    settled(store.write(scene, settled(ENTRY_LOCKS.read(addon, scene)).toggled("Exposure", "gain").toggled("Exposure", "")))
    reopened = blend_file.reload()
    loaded = settled(ENTRY_LOCKS.read(addon, reopened))
    assert loaded.of("Exposure") == {"", "gain"}
    settled(store.write(reopened, loaded.toggled("Exposure", "")))
    assert settled(ENTRY_LOCKS.read(addon, reopened)).of("Exposure") == {"gain"}


# --- [LAYERS]


def test_a_composite_takes_what_is_shown_and_no_matte_in_use() -> None:
    """A matte stays out while the layer above uses it, and is back once that one is hidden or another one is solo."""
    base, matte, matted, hidden = StackLayer("Base"), StackLayer("Matte"), StackLayer("Matted", matte=TrackMatte()), StackLayer("Hidden", visible=False)

    def composited(*layers: StackLayer) -> list[str]:
        return [layer.name for layer in LayerStack(layers).composited()]

    assert composited(base, matte, matted, hidden) == ["Base", "Matted"]
    assert composited(base, matte, replace(matted, visible=False)) == ["Base", "Matte"]
    assert composited(base, replace(matte, solo=True), matted) == ["Matte"]


def test_a_key_stays_with_its_layer_effect_and_mask() -> None:
    """Find a moved layer, an effect copied, or moved to another layer, and what is left of two masks under the keys they had."""
    base = StackLayer("Base", Adjustment(), (Entry(_Glare()), Entry(_RivalA())))
    stack = LayerStack((base, StackLayer("Middle"), StackLayer("Masked", blend=Blend(masks=(BlendMask(), BlendMask())))))
    glare = StackPlace("layer_1", "glare_1")
    assert [layer.key for layer in settled(stack.moved(StackPlace("layer_1"), 1)).layers] == ["layer_2", "layer_1", "layer_3"]
    moved = settled(stack.moved(glare, 0, layer="layer_3"))
    assert moved.effects["glare_1"] == (moved.layers[2], stack.effects["glare_1"][1])
    doubled, copies = settled(stack.copied(glare))
    assert [entry.key for entry in doubled.layers[0].effects] == ["glare_1", "glare_2", "rival_a_1"]
    assert copies == {glare: StackPlace("layer_1", "glare_2")}
    masked = settled(settled(stack.removed(StackPlace("layer_3", mask="mask_1"))).added(StackPlace("layer_3"), BlendMask()))
    assert [mask.key for mask in masked.layers[2].blend.masks] == ["mask_2", "mask_1"]
    refused(stack.layer("layer_9"), Reason.ABSENT)
    refused(stack.removed(StackPlace("layer_1", "glare_9")), Reason.ABSENT)


def test_a_stack_keeps_its_values_while_another_one_runs(effects: SceneEffects) -> None:
    """Read a view layer, run a second stack in place of the first, and go back."""
    stacks, rendered = SceneStacks(effects), RenderPass(layer=effects.scene.view_layers[0].name)
    first = settled(stacks.add(LayerStack((StackLayer("Main", rendered, (Entry(_Glare()),)),))))
    (source,) = (node for node in settled(first.group).nodes if isinstance(node, bpy.types.CompositorNodeRLayers))
    assert (source.scene, source.layer) == (effects.scene, rendered.layer)
    settled(settled(first.effect("glare_1")).enter({"tint": (0.75, 0.5, 0.125, 1.0)}))
    second = settled(stacks.add())
    assert settled(stacks.find()) == second
    settled(stacks.switch(first.owner.name))
    assert settled(stacks.find()) == first
    (layer,) = settled(first.read()).layers
    assert (layer.name, layer.source, layer.effects[0].record) == ("Main", rendered, _Glare(tint=(0.75, 0.5, 0.125, 1.0)))


def test_twelve_layers_keep_values_and_keyframes_through_edits_undo_and_a_reopened_file(effects: SceneEffects, blend_file: BlendFile) -> None:
    """Move, copy and remove a layer whose glare is keyed over 240 frames, beside a grade under a mask."""
    scene = effects.scene
    scene.frame_start, scene.frame_end = 1, 240
    mask = BlendMask(operation=MaskOperation.SUBTRACT, shape=MaskShape(feather=0.125))
    layers = (
        StackLayer("Glare", Adjustment(), (Entry(_Glare(tint=(1.0, 0.5, 0.25, 1.0))),)),
        *(StackLayer(f"Grade {index}", Adjustment(), (Entry(_RivalA()),)) for index in range(10)),
        StackLayer("Masked", Adjustment(), (Entry(_RivalA(), blend=Blend(opacity=0.25, masks=(mask,))),)),
    )
    stack = settled(SceneStacks(effects).add(LayerStack(layers)))
    strength = settled(stack.effect("glare_1").bind(lambda glare: glare.input("strength")))
    for frame, value in ((1, 0.0), (240, 2.0)):
        settled(write(strength, {"value": value}))
        assert strength.keyframe_insert("value", frame=frame)
    scene.frame_set(scene.frame_end)

    first = StackPlace("layer_1")
    settled(stack.change(lambda held: held.moved(first, len(layers) - 1)))
    copy = settled(stack.duplicate(first))
    settled(stack.change(lambda held: held.removed(first)))
    edited = settled(stack.read())
    masked, glare = edited.layers[-2:]
    assert [layer.name for layer in edited.layers] == [*(f"Grade {index}" for index in range(10)), "Masked", "Glare"]
    assert (glare.key, glare.effects[0].record) == (copy.layer, _Glare(tint=(1.0, 0.5, 0.25, 1.0), strength=2.0))
    assert settled(Look.of(layers[-1]).matches(masked))
    assert masked.effects[0].blend is not None
    assert masked.effects[0].blend.masks[0].key == "mask_1"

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
