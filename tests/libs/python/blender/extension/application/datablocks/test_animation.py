"""Keys, drivers and what a removed struct leaves of them, as Blender plays them."""

import bpy
from bpy_extras import anim_utils
import numpy
from numpy.typing import ArrayLike, NDArray

from rasm.datablocks.animation.curves import animate, Animation, clear_animation, copy_animation, FModifier, Keyframes, sample
from rasm.datablocks.animation.nla import place_nla_strips
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_samples_are_what_blender_plays(scene: bpy.types.Scene) -> None:
    """Whole arrays, custom properties, whole numbers and flags stop at the limits and take the steps of their member, in the scene and in a sample taken without it."""
    item = bpy.data.objects.new("Walker", None)
    scene.collection.objects.link(item)
    item["phase"] = 0.0
    limits = item.id_properties_ui("phase")
    assert limits is not None
    limits.update(max=0.5)

    def case(path: str, keys: ArrayLike, expected: ArrayLike, modifiers: tuple[FModifier, ...] = ()) -> tuple[Animation, NDArray[numpy.float64]]:
        source = Keyframes(frames=(1.0, 11.0), values=numpy.asarray(keys, dtype=numpy.float64), interpolation="LINEAR")
        return Animation(path=path, source=source, modifiers=modifiers), numpy.asarray(expected, dtype=numpy.float64)

    cases = (
        case("location", ((0.0, 2.0, 4.0), (10.0, 2.0, -6.0)), ((2.0, 2.0, 2.0), (10.0, 2.0, -6.0))),
        case("empty_display_size", (1.0, 11.0), (3.0, 6.0), (FModifier(kind="LIMITS", values={"use_max_y": True, "max_y": 6.0}),)),
        case('["phase"]', (0.0, 1.0), (0.2, 0.5)),
        case("pass_index", (0.0, 99999.0), (20000, 32767)),
        case("hide_render", (0.0, 1.0), (False, True)),
    )
    assert settled(animate((item, animation) for animation, _ in cases))
    assert not settled(animate((item, animation) for animation, _ in cases))

    def played(path: str, frame: int) -> NDArray[numpy.float64]:
        scene.frame_set(frame)
        return numpy.array(item.evaluated_get(bpy.context.evaluated_depsgraph_get()).path_resolve(path), dtype=numpy.float64)

    for path, expected in ((animation.path, expected) for animation, expected in cases):
        numpy.testing.assert_allclose(settled(sample(item, path, (3.0, 11.0))), expected, rtol=1e-6, err_msg=path)
        numpy.testing.assert_allclose([played(path, frame) for frame in (3, 11)], expected, rtol=1e-6, err_msg=path)
    refused(animate(((item, Animation(path='["missing"]', source=Keyframes(frames=(1.0,), values=(1.0,)))),)), Reason.ABSENT)


def test_keys_of_a_node_lie_on_the_tree_that_holds_it() -> None:
    """Blender plays an embedded tree from its own animation, whichever data-block a path starts at."""
    material = bpy.data.materials.new("Skin")
    tree = material.node_tree
    assert tree is not None
    tree.nodes.new(bpy.types.ShaderNodeValue.__name__).name = "Dirt"
    settled(animate(((material, Animation(path='node_tree.nodes["Dirt"].outputs[0].default_value', source=Keyframes(frames=(1.0,), values=(0.75,)))),)))
    assert tree.animation_data is not None
    assert material.animation_data is None


def test_an_effect_takes_up_no_animation_of_a_removed_one_of_its_name(scene: bpy.types.Scene) -> None:
    """Blender keeps the F-curves of a removed effect at its name, where the next effect of that name reads them."""
    effects = scene.compositor_effects
    removed, kept = effects.new(name="Glare"), effects.new(name="Glare Wide")
    for effect in (removed, kept):
        effect.enable_for_render = False
        assert effect.keyframe_insert("enable_for_render", frame=1)
        effect.driver_add("enable_for_preview")

    assert settled(clear_animation(removed)) == 2
    effects.remove(removed)
    effects.new(name="Glare")
    kept.enable_for_render = True
    scene.frame_set(1)

    evaluated = scene.evaluated_get(bpy.context.evaluated_depsgraph_get())
    assert {effect.name: effect.enable_for_render for effect in evaluated.compositor_effects} == {"Glare": True, "Glare Wide": False}
    animation = scene.animation_data
    assert animation is not None
    assert [driver.data_path for driver in animation.drivers] == ['compositor_effects["Glare Wide"].enable_for_preview']


def test_copied_animation_replaces_what_the_target_held_in_another_scene(scene: bpy.types.Scene) -> None:
    """Keys, drivers and nothing of the target's own move to a struct of another data-block, and the source keeps its own."""
    other = bpy.data.scenes.new("Other")
    source, target = scene.compositor_effects.new(name="Glare"), other.compositor_effects.new(name="Bloom")
    source.enable_for_render = False
    assert source.keyframe_insert("enable_for_render", frame=3)
    source.driver_add("enable_for_preview")
    assert target.keyframe_insert("enable_for_preview", frame=8)

    assert settled(copy_animation(source, target)) == 2

    def held(owner: bpy.types.Scene) -> tuple[set[tuple[str, tuple[float, ...]]], set[str]]:
        animation = owner.animation_data
        assert animation is not None
        bag = anim_utils.animdata_get_channelbag_for_assigned_slot(animation)
        assert bag is not None
        return {(curve.data_path, tuple(key.co.x for key in curve.keyframe_points)) for curve in bag.fcurves}, {driver.data_path for driver in animation.drivers}

    assert held(other) == ({('compositor_effects["Bloom"].enable_for_render', (3.0,))}, {'compositor_effects["Bloom"].enable_for_preview'})
    assert held(scene) == ({('compositor_effects["Glare"].enable_for_render', (3.0,))}, {'compositor_effects["Glare"].enable_for_preview'})


def test_a_successor_plays_the_action_and_the_strips_of_the_character_it_replaces(scene: bpy.types.Scene) -> None:
    """Strips play below the action, and what the successor had goes. A local action is its own from then on."""
    source, target = (bpy.data.objects.new(name, None) for name in ("Walker", "Guest"))
    for item in (source, target):
        scene.collection.objects.link(item)

    def keyed(item: bpy.types.Object, path: str, first: float, last: float) -> bpy.types.AnimData:
        settled(animate(((item, Animation(path=path, source=Keyframes(frames=(1.0, 11.0), values=(first, last), interpolation="LINEAR"))),)))
        assert item.animation_data is not None
        return item.animation_data

    stride = keyed(source, "location[0]", 0.0, 10.0)
    assert stride.action_slot is not None
    settled(place_nla_strips({source: stride.action_slot}, frame=21.0))
    stride.action = None
    keyed(source, "location[1]", 5.0, 5.0)
    keyed(target, "location[2]", 7.0, 7.0)
    target.location.z = 0.0

    assert settled(copy_animation(source, target)) == 2

    scene.frame_set(26)
    depsgraph = bpy.context.evaluated_depsgraph_get()
    numpy.testing.assert_allclose([item.evaluated_get(depsgraph).location for item in (source, target)], [(5.0, 5.0, 0.0)] * 2, atol=1e-5)
    assert target.animation_data is not None
    assert target.animation_data.action != stride.action
