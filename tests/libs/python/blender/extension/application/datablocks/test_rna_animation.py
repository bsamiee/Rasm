"""RNA callbacks and native animation evaluation."""

from typing import Annotated

import bpy
from expression import Ok
import numpy
import pytest

from rasm.addons.lifecycle.callbacks import Handler
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.definitions import PropertyCallbacks
from rasm.blender_host.addons import Registered
from rasm.datablocks.animation.curves import animate, Animation, clear_animation, copy_animation, Driver, FModifier, Keyframes, sample
from rasm.datablocks.animation.nla import place_nla_strips
from rasm.datablocks.ids.scopes import Scenes, ViewLayers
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
    settings = settled(attachment.read(registered((attachment,)), scene))

    settings.amount = 3.5
    assert observed == [pytest.approx(3.5)]
    selections = ("opt_2", "opt_0", "opt_1")

    def select(value: str) -> str:
        settings.dynamic = value
        return settings.dynamic

    assert tuple(map(select, selections)) == selections


def test_animation_slotted_actions_drivers_modifiers_and_sampled_projection(registered: Registered, scene: bpy.types.Scene) -> None:
    """`animate` creates slotted actions without redundant `animation_data_create`, supports drivers and modifiers, and `sample` projects float/int/bool channels."""
    attachment = Attachment(key="anim_probe", form=_CallbackHost, owner=bpy.types.Scene)
    active = registered((attachment,))
    group = active.identifier(attachment.key)
    settled(attachment.read(active, scene)).amount = 2.0

    keyed = Animation(path=f"{group}.amount", source=Keyframes(frames=(1.0, 5.0), values=(10.0, 50.0)), modifiers=(FModifier(kind="LIMITS", values={"use_max_y": True, "max_y": 35.0}),))
    assert settled(animate(((scene, keyed),))) is True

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

    assert settled(animate(((scene, keyed),))) is False
    depsgraph.update()
    assert scene.session_uid not in updated

    assert settled(sample(scene, keyed.path, (1.0, 3.0, 5.0))).tolist() == pytest.approx([10.0, 30.0, 35.0], abs=1e-4)
    scene.frame_set(5)
    assert scene.evaluated_get(depsgraph).path_resolve(keyed.path) == pytest.approx(35.0)

    assert settled(clear_animation(scene, (keyed.path,))) == 1
    assert settled(sample(scene, keyed.path, (1.0, 2.0), default=9.5)).tolist() == [9.5, 9.5]

    cases = (("counter", (1.0, 2.0, 3.0), (3.2, 3.8, 99.0), (3.0, 4.0, 20.0)), ("flag", (1.0, 2.0), (0.4, 1.0), (0.0, 1.0)))
    for member, frames, values, expected in cases:
        path = f"{group}.{member}"
        settled(animate(((scene, Animation(path=path, source=Keyframes(frames=frames, values=values))),)))
        assert settled(sample(scene, path, frames)).tolist() == list(expected), member

    target = bpy.data.objects.new("Driver target", None)
    target.location = (-1.0, -3.0, 4.0)
    scene.collection.objects.link(target)
    assert settled(sample(target, "location", (1.0,))).tolist() == [[-1.0, -3.0, 4.0]]

    driven = Animation(path="location[0]", source=Driver(values={"type": "SCRIPTED", "expression": "frame * 2.0"}))
    assert settled(animate(((target, driven),))) is True
    assert settled(animate(((target, driven),))) is False
    scene.frame_set(7)
    assert target.evaluated_get(depsgraph).location.to_tuple() == (14.0, -3.0, 4.0)

    settled(clear_animation(target, (driven.path,)))
    target.location.x = -4.0
    scene.frame_set(9)
    assert target.evaluated_get(depsgraph).location.to_tuple() == (-4.0, -3.0, 4.0)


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

    extra_scene = bpy.data.scenes.new("VisibleExtra")
    runtime_scene = bpy.data.scenes.new("HiddenRuntime")
    runtime_scene.is_runtime_data = True
    assert set(settled(Scenes().owners(bpy.context))) == {scene, extra_scene}
    assert set(settled(ViewLayers().owners(bpy.context))) == {scene.view_layers[0], extra_scene.view_layers[0]}
    refused(Scenes(names=("NoSuchScene",)).owners(bpy.context), Reason.ABSENT)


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
