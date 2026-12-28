"""RNA callbacks and native animation evaluation."""

from contextlib import ExitStack
from typing import Annotated

import bpy
from bpy_extras import anim_utils
from expression import Ok
import pytest

from rasm.addons.lifecycle.callbacks import Handler
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.definitions import PropertyCallbacks
from rasm.blender_host.addons import Registered
from rasm.datablocks.animation.curves import animate, Animation, clear_animation, copy_animation, Driver, FModifier, Keyframes, sample
from rasm.datablocks.ids import scopes
from rasm.datablocks.rna.conditions import Equals, JobRunning, Present
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [FIXTURES] -------------------------------------------------------------------------


class _CallbackHost(bpy.types.PropertyGroup):
    """Property group exercising static positional-only update callbacks and dynamic enum string interning."""

    amount: Annotated[float, bpy.props.FloatProperty(default=1.0)]
    dynamic: Annotated[str, bpy.props.EnumProperty(items=(("INIT", "Init", "", "NONE", 0),))]
    counter: Annotated[int, bpy.props.IntProperty(default=0, min=-5, max=20)]
    flag: Annotated[bool, bpy.props.BoolProperty(default=False)]


# --- [TESTS] ----------------------------------------------------------------------------


def test_hosted_callbacks_enforce_arity_and_intern_dynamic_enum_strings(registered: Registered, scene: bpy.types.Scene) -> None:
    """`Attachment` callbacks bind positional-only update handlers and retain dynamic enum strings across repeated queries."""
    observed: list[float] = []

    def on_amount(owner: _CallbackHost, _ctx: bpy.types.Context, /) -> None:
        observed.append(owner.amount)

    def dynamic_items(_owner: _CallbackHost, _ctx: bpy.types.Context | None) -> tuple[tuple[str, str, str, str, int], ...]:
        return enum_items((f"opt_{i}", f"Option {i}", f"Item {i}") for i in range(3))

    attachment = Attachment(
        key="cb_probe", form=_CallbackHost, owner=bpy.types.Scene, callbacks=lambda _addon: {"amount": PropertyCallbacks(update=on_amount), "dynamic": PropertyCallbacks(items=dynamic_items)}
    )
    active = registered((attachment,))
    settings = settled(attachment.read(active, scene))

    settings.amount = 3.5
    assert observed == [pytest.approx(3.5)]
    selections = ("opt_2", "opt_0", "opt_1")

    def select(value: str) -> str:
        settings.dynamic = value
        return settings.dynamic

    assert tuple(map(select, selections)) == selections


def test_keys_write_no_change_twice_and_read_as_the_member_stores_them(registered: Registered, scene: bpy.types.Scene) -> None:
    """A second write of the same keys leaves the scene untagged, and samples keep the limits and steps of integer and Boolean members."""
    attachment = Attachment(key="anim_probe", form=_CallbackHost, owner=bpy.types.Scene)
    group = registered((attachment,)).identifier(attachment.key)
    keyed = Animation(path=f"{group}.amount", source=Keyframes(frames=(1.0, 5.0), values=(10.0, 50.0)), modifiers=(FModifier(kind="LIMITS", values={"use_max_y": True, "max_y": 35.0}),))
    assert settled(animate(((scene, keyed),)))

    updated: set[int] = set()

    def observed(_scene: bpy.types.Scene, depsgraph: bpy.types.Depsgraph, /) -> Ok[None]:
        updated.update(original.session_uid for item in depsgraph.updates if (owner := item.id) is not None and (original := owner.original) is not None)
        return Ok(None)

    depsgraph = bpy.context.evaluated_depsgraph_get()
    registered((Handler(bpy.app.handlers.depsgraph_update_post, observed),))
    scene.animation_data_create()
    depsgraph.update()
    assert scene.session_uid in updated
    updated.clear()

    assert not settled(animate(((scene, keyed),)))
    depsgraph.update()
    assert scene.session_uid not in updated
    assert settled(sample(scene, keyed.path, (1.0, 3.0, 5.0))) == pytest.approx((10.0, 30.0, 35.0), abs=1e-4)

    assert settled(clear_animation(scene, (keyed.path,))) == 1
    assert settled(sample(scene, keyed.path, (1.0, 2.0), default=9.5)).tolist() == [9.5, 9.5]

    cases = (("counter", (1.0, 2.0, 3.0), (3.2, 3.8, 99.0), (3.0, 4.0, 20.0)), ("flag", (1.0, 2.0), (0.4, 1.0), (0.0, 1.0)))
    settled(animate((scene, Animation(path=f"{group}.{member}", source=Keyframes(frames=frames, values=values))) for member, frames, values, _ in cases))
    assert [settled(sample(scene, f"{group}.{member}", frames)).tolist() for member, frames, _, _ in cases] == [list(stored) for _, _, _, stored in cases]


def test_keys_reach_custom_properties_node_inputs_and_whole_arrays(scene: bpy.types.Scene) -> None:
    """A path keys what Blender's own `path_resolve` reads from it, on the data-block that holds it, and evaluation plays every channel."""
    item = bpy.data.objects.new("Walker", None)
    scene.collection.objects.link(item)
    item["phase"] = 0.0
    limits = item.id_properties_ui("phase")
    assert limits is not None
    limits.update(max=0.5)
    material = bpy.data.materials.new("Skin")
    tree = material.node_tree
    assert tree is not None
    value = tree.nodes.new(bpy.types.ShaderNodeValue.__name__)
    value.name = "Dirt"

    settled(
        animate((
            (item, Animation(path='["phase"]', source=Keyframes(frames=(1.0, 11.0), values=(0.0, 1.0), interpolation="LINEAR"))),
            (item, Animation(path="location", source=Keyframes(frames=(1.0, 11.0), values=((0.0, 2.0, 4.0), (10.0, 2.0, -6.0)), interpolation="LINEAR"))),
            (material, Animation(path='node_tree.nodes["Dirt"].outputs[0].default_value', source=Keyframes(frames=(1.0,), values=(0.75,)))),
        ))
    )

    scene.frame_set(6)
    evaluated = item.evaluated_get(bpy.context.evaluated_depsgraph_get())
    assert evaluated.location.to_tuple() == pytest.approx((5.0, 2.0, -1.0))
    assert evaluated["phase"] == pytest.approx(0.5)
    assert settled(sample(item, "location", (1.0, 6.0))).tolist() == [[0.0, 2.0, 4.0], [5.0, 2.0, -1.0]]
    assert settled(sample(item, "location[2]", (11.0,))).tolist() == [-6.0]
    assert settled(sample(item, '["phase"]', (3.0, 11.0))) == pytest.approx((0.2, 0.5))
    assert tree.animation_data is not None
    assert material.animation_data is None
    refused(animate(((item, Animation(path='["missing"]', source=Keyframes(frames=(1.0,), values=(1.0,)))),)), Reason.ABSENT)


def test_a_driver_replaces_a_channel_until_it_is_cleared(scene: bpy.types.Scene) -> None:
    """A driven element plays its expression, and the member's own value returns once the driver goes."""
    target = bpy.data.objects.new("Driver target", None)
    target.location = (-1.0, -3.0, 4.0)
    scene.collection.objects.link(target)
    driven = Animation(path="location[0]", source=Driver(values={"type": "SCRIPTED", "expression": "frame * 2.0"}))
    assert settled(animate(((target, driven),)))
    assert not settled(animate(((target, driven),)))
    depsgraph = bpy.context.evaluated_depsgraph_get()
    scene.frame_set(7)
    assert target.evaluated_get(depsgraph).location.to_tuple() == (14.0, -3.0, 4.0)

    settled(clear_animation(target, ("location[0]",)))
    target.location.x = -4.0
    scene.frame_set(9)
    assert target.evaluated_get(depsgraph).location.to_tuple() == (-4.0, -3.0, 4.0)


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


def test_conditions_algebra_and_scopes_skip_runtime_scenes(scene: bpy.types.Scene) -> None:
    """`Condition` combinators (`&`, `|`, `~`) evaluate accurately and `Scenes` scope excludes `is_runtime_data` scenes."""
    start_is_1 = Equals(descriptor=Descriptor.of(bpy.types.Scene, "frame_start", bpy.types.IntProperty), accepted=(1,))
    has_camera = Present(descriptor=Descriptor.of(bpy.types.Scene, "camera", bpy.types.PointerProperty))
    no_render = ~JobRunning(kind="RENDER")

    assert start_is_1.holds(bpy.context) is True
    assert has_camera.holds(bpy.context) is False
    assert (start_is_1 & ~has_camera & no_render).holds(bpy.context) is True
    assert (has_camera | start_is_1).holds(bpy.context) is True
    assert (~start_is_1).holds(bpy.context) is False
    assert (~no_render).holds(bpy.context) is False

    with ExitStack() as cleanup:
        extra_scene = bpy.data.scenes.new("VisibleExtra")
        cleanup.callback(bpy.data.scenes.remove, extra_scene)
        runtime_scene = bpy.data.scenes.new("HiddenRuntime")
        cleanup.callback(bpy.data.scenes.remove, runtime_scene)
        runtime_scene.is_runtime_data = True
        found = settled(scopes.Scenes().owners(bpy.context))
        assert scene in found
        assert extra_scene in found
        assert runtime_scene not in found

        layers = settled(scopes.ViewLayers().owners(bpy.context))
        assert scene.view_layers[0] in layers
        assert runtime_scene.view_layers[0] not in layers
        refused(scopes.Scenes(names=("NoSuchScene",)).owners(bpy.context), Reason.ABSENT)
