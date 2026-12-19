"""`choices` CRC32 float32 bounds, `Attachment` callback hosting & string interning, slotted `Animation` F-curves/drivers/sampling, and `Condition`/`Scope` algebra."""

from contextlib import ExitStack, nullcontext
from typing import Annotated

import bpy
from expression import Ok, Some
import numpy
import pytest

from rasm.blender.data.lifecycle.registration import DepsgraphHandler
from rasm.blender.data.rna import conditions
from rasm.blender.data.rna.animation import Animation, Driven, Keys, Modifier, sampled
from rasm.blender.data.rna.conditions import Job, Present, Setting
from rasm.blender.data.rna.descriptors import Descriptor
from rasm.blender.data.rna.enums import choices
from rasm.blender.data.rna.properties import Callbacks
from rasm.blender.settings.attachments import Attachment
from rasm.blender_host.plugin import Registered
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [MODELS] ---------------------------------------------------------------------------


class _CallbackHost(bpy.types.PropertyGroup):
    """Property group exercising static positional-only update callbacks and dynamic enum string interning."""

    amount: Annotated[float, bpy.props.FloatProperty(default=1.0)]
    dynamic: Annotated[str, bpy.props.EnumProperty(items=(("INIT", "Init", "", "NONE", 0),))]
    counter: Annotated[int, bpy.props.IntProperty(default=0, min=-5, max=20)]
    flag: Annotated[bool, bpy.props.BoolProperty(default=False)]


# --- [OPERATIONS] -----------------------------------------------------------------------


def test_choices_crc32_fits_float32_and_refuses_conflicts() -> None:
    """`choices` produces exact float32-representable 24-bit values, preserves static host values, and raises `ValueError` on conflicting values."""
    items = choices((("alpha", "Alpha", "desc"), ("beta", "Beta", None)))
    assert len(items) == 2
    assert all(isinstance(desc, str) and icon == "NONE" and 0 <= value < (1 << 24) and int(numpy.float32(value)) == value for _, _, desc, icon, value in items)

    host_prop = Descriptor.of(bpy.types.Light, ("type",), bpy.types.EnumProperty).prop
    host_items = choices(host_prop.enum_items)
    assert {item[0]: item[4] for item in host_items} == {item.identifier: item.value for item in host_prop.enum_items}

    with pytest.raises(ValueError, match="dup"):
        choices((("dup", "A", "", "NONE", 1), ("dup", "B", "gen")))


def test_hosted_callbacks_enforce_arity_and_intern_dynamic_enum_strings(registered: Registered, scene: bpy.types.Scene) -> None:
    """`Attachment` callbacks bind positional-only update handlers and retain dynamic enum strings across repeated queries."""
    observed: list[float] = []

    def on_amount(owner: _CallbackHost, _ctx: bpy.types.Context) -> None:
        observed.append(owner.amount)

    def dynamic_items(_owner: _CallbackHost, _ctx: bpy.types.Context | None) -> tuple[tuple[str, str, str, str, int], ...]:
        return choices((f"opt_{i}", f"Option {i}", f"Item {i}") for i in range(3))

    attachment = Attachment(
        key="cb_probe", form=_CallbackHost, owner=bpy.types.Scene, callbacks=Some(lambda _identity: nullcontext({"amount": Callbacks(update=on_amount), "dynamic": Callbacks(items=dynamic_items)}))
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
    """`Animation` creates slotted actions without redundant `animation_data_create`, supports drivers and modifiers, and `sampled` projects float/int/bool/enum channels."""
    attachment = Attachment(key="anim_probe", form=_CallbackHost, owner=bpy.types.Scene)
    active = registered((attachment,))
    prop_name = active.identifier(attachment.key)
    settings = settled(attachment.read(active, scene))
    settings.amount = 2.0

    keyed = Animation(path=(prop_name, "amount"), source=Keys(points=((1.0, 10.0), (5.0, 50.0))), modifiers=(Modifier(kind="LIMITS", values={("use_max_y",): True, ("max_y",): 35.0}),))
    assert settled(keyed.apply(scene)) is True

    updated: set[int] = set()

    def observed(_scene: bpy.types.Scene, depsgraph: bpy.types.Depsgraph, /) -> Ok[None]:
        updated.update(original.session_uid for item in depsgraph.updates if (owner := item.id) is not None and (original := owner.original) is not None)
        return Ok(None)

    depsgraph = bpy.context.evaluated_depsgraph_get()
    registered((DepsgraphHandler(handlers=bpy.app.handlers.depsgraph_update_post, body=observed),))
    scene.animation_data_create()
    depsgraph.update()
    assert scene.session_uid in updated
    updated.clear()

    assert settled(keyed.apply(scene)) is False
    depsgraph.update()
    assert scene.session_uid not in updated

    samples = settled(sampled(scene, (prop_name, "amount"), (1.0, 3.0, 5.0)))
    assert samples[0] == pytest.approx(10.0, abs=1e-4)
    assert samples[2] == pytest.approx(35.0, abs=1e-4)
    assert 10.0 < samples[1] < 35.0

    settled(keyed.clear(scene))
    unkeyed = settled(sampled(scene, (prop_name, "amount"), (1.0, 2.0), proposed=Some(9.5)))
    assert unkeyed == (9.5, 9.5)

    cases = (("counter", ((1.0, 3.2), (2.0, 3.8), (3.0, 99.0)), (1.0, 2.0, 3.0), (3.0, 4.0, 20.0)), ("flag", ((1.0, 0.4), (2.0, 1.0)), (1.0, 2.0), (0.0, 1.0)))

    def animated(member: str, points: tuple[tuple[float, float], ...], frames: tuple[float, ...]) -> tuple[float, ...]:
        path = (prop_name, member)
        settled(Animation(path=path, source=Keys(points=points)).apply(scene))
        return settled(sampled(scene, path, frames))

    assert [animated(member, points, frames) for member, points, frames, _ in cases] == [expected for _, _, _, expected in cases]

    cube = bpy.data.objects.new("AnimCube", None)
    scene.collection.objects.link(cube)
    refused(sampled(cube, ("location",), (1.0,)), Reason.ABSENT)

    driven = Animation(path=("location", 0), source=Driven(values={("type",): "SCRIPTED", ("expression",): "frame * 2.0"}))
    assert settled(driven.apply(cube)) is True
    assert settled(driven.apply(cube)) is False
    assert cube.animation_data is not None
    assert len(cube.animation_data.drivers) == 1
    settled(driven.clear(cube))
    assert len(cube.animation_data.drivers) == 0


def test_conditions_algebra_and_scopes_skip_runtime_scenes(scene: bpy.types.Scene) -> None:
    """`Condition` combinators (`&`, `|`, `~`) evaluate accurately and `Scenes` scope excludes `is_runtime_data` scenes."""
    start_is_1 = Setting(descriptor=Descriptor.of(bpy.types.Scene, ("frame_start",), bpy.types.IntProperty), accepted=(1,))
    has_camera = Present(descriptor=Descriptor.of(bpy.types.Scene, ("camera",), bpy.types.PointerProperty))
    no_render = Job(kind="RENDER")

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
        found = settled(conditions.Scenes().owners(bpy.context))
        assert scene in found
        assert extra_scene in found
        assert runtime_scene not in found

        layers = settled(conditions.ViewLayers().owners(bpy.context))
        assert scene.view_layers[0] in layers
        assert runtime_scene.view_layers[0] not in layers
        refused(conditions.Scenes(names=("NoSuchScene",)).owners(bpy.context), Reason.ABSENT)
