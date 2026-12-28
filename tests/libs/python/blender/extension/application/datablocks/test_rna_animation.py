"""RNA callbacks and native animation evaluation."""

from contextlib import ExitStack
from typing import Annotated

import bpy
from bpy_extras import anim_utils
from expression import Ok, Some
import pytest

from rasm.addons.lifecycle.callbacks import Handler
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.forms import PropertyCallbacks
from rasm.blender_host.addons import Registered
from rasm.datablocks.animation.curves import Animation, clear_animation, copy_animation, Driver, FModifier, Keyframes, sample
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


def test_animation_slotted_actions_drivers_modifiers_and_sampled_projection(registered: Registered, scene: bpy.types.Scene) -> None:
    """`Animation` creates slotted actions without redundant `animation_data_create`, supports drivers and modifiers, and `sample` projects float/int/bool/enum channels."""
    attachment = Attachment(key="anim_probe", form=_CallbackHost, owner=bpy.types.Scene)
    active = registered((attachment,))
    prop_name = active.identifier(attachment.key)
    settings = settled(attachment.read(active, scene))
    settings.amount = 2.0

    keyed = Animation(path=(prop_name, "amount"), source=Keyframes(points=((1.0, 10.0), (5.0, 50.0))), modifiers=(FModifier(kind="LIMITS", values={("use_max_y",): True, ("max_y",): 35.0}),))
    assert settled(keyed.apply(scene)) is True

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

    assert settled(keyed.apply(scene)) is False
    depsgraph.update()
    assert scene.session_uid not in updated

    samples = settled(sample(scene, (prop_name, "amount"), (1.0, 3.0, 5.0)))
    assert samples == pytest.approx((10.0, 30.0, 35.0), abs=1e-4)
    scene.frame_set(5)
    evaluated = scene.evaluated_get(depsgraph)
    assert getattr(evaluated, prop_name).amount == pytest.approx(35.0)

    settled(keyed.clear(scene))
    unkeyed = settled(sample(scene, (prop_name, "amount"), (1.0, 2.0), proposed=Some(9.5)))
    assert unkeyed == (9.5, 9.5)

    cases = (("counter", ((1.0, 3.2), (2.0, 3.8), (3.0, 99.0)), (1.0, 2.0, 3.0), (3.0, 4.0, 20.0)), ("flag", ((1.0, 0.4), (2.0, 1.0)), (1.0, 2.0), (0.0, 1.0)))

    def animated(member: str, points: tuple[tuple[float, float], ...], frames: tuple[float, ...]) -> tuple[float, ...]:
        path = (prop_name, member)
        settled(Animation(path=path, source=Keyframes(points=points)).apply(scene))
        return settled(sample(scene, path, frames))

    assert [animated(member, points, frames) for member, points, frames, _ in cases] == [expected for _, _, _, expected in cases]

    target = bpy.data.objects.new("Driver target", None)
    target.location = (-1.0, -3.0, 4.0)
    scene.collection.objects.link(target)
    refused(sample(target, ("location",), (1.0,)), Reason.ABSENT)

    driven = Animation(path=("location", 0), source=Driver(values={("type",): "SCRIPTED", ("expression",): "frame * 2.0"}))
    assert settled(driven.apply(target)) is True
    assert settled(driven.apply(target)) is False
    scene.frame_set(7)
    assert target.evaluated_get(depsgraph).location.to_tuple() == (14.0, -3.0, 4.0)

    settled(driven.clear(target))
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
    start_is_1 = Equals(descriptor=Descriptor.of(bpy.types.Scene, ("frame_start",), bpy.types.IntProperty), accepted=(1,))
    has_camera = Present(descriptor=Descriptor.of(bpy.types.Scene, ("camera",), bpy.types.PointerProperty))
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
