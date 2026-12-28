"""Native registration, rollback, and resource lifetime."""

from base64 import b64encode
from collections.abc import Generator, Iterator
from contextlib import contextmanager, ExitStack
from dataclasses import dataclass
from itertools import repeat
import logging
from pathlib import Path
from typing import Annotated, override, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, Some
import msgspec

from rasm.addons.lifecycle.callbacks import SceneHandler
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.lifecycle.scheduler import Scheduler, WorkStep
from rasm.addons.lifecycle.telemetry import Telemetry
from rasm.addons.registration.declarations import Registration
from rasm.addons.registration.registries import CliCommand
from rasm.addons.registration.resources import Resource
from rasm.addons.settings.attachments import Attachment
from rasm.blender_host.addons import Registered
from rasm.blender_host.plugin import BlendFile, Extension
from rasm.datablocks.errors import BlenderReason
from rasm.records.faults import Fault, Outcome, Reason
from rasm.testing.outcomes import refused, settled

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [FIXTURES] -------------------------------------------------------------------------


class ProbeSettings(bpy.types.PropertyGroup):
    """Scene state scoped to extension registration."""

    samples: Annotated[int, bpy.props.IntProperty(name="Samples", default=13)]


class CycleA(bpy.types.PropertyGroup):
    """Cyclic pointer group A."""


class CycleB(bpy.types.PropertyGroup):
    """Cyclic pointer group B."""


CycleA.__annotations__ = {"b": bpy.props.PointerProperty(type=CycleB)}
CycleB.__annotations__ = {"a": bpy.props.PointerProperty(type=CycleA)}


class ForeignOperator(bpy.types.Operator):
    """Operator held independently of `Registration`."""

    bl_idname = "rasmtest.foreign"
    bl_label = "Foreign operator"

    @override
    def execute(self, context: bpy.types.Context) -> "set[rna_enums.OperatorReturnItems]":
        """Marks execution on the active scene."""
        assert context.scene is not None
        context.scene["foreign_ran"] = True
        return {"FINISHED"}


class RefusingOperator(ForeignOperator):
    """Operator whose `register` hook raises after Blender acquires the class."""

    bl_idname = "rasmtest.refusal"
    bl_label = "Refusing operator"

    @classmethod
    def register(cls) -> None:
        """Declines registration late."""
        raise RuntimeError("refused by registration hook")


class RefusingGroup(bpy.types.PropertyGroup):
    """Property group whose `register` hook raises so immutability of `__name__` can be verified."""

    @classmethod
    def register(cls) -> None:
        """Declines registration without mutating original class metadata."""
        raise RuntimeError("group refused")


class _Payload(msgspec.Struct, frozen=True, kw_only=True):
    """CLI payload decoded from base64 JSON."""

    count: int
    label: str


@dataclass(frozen=True, slots=True)
class _Work(WorkStep):
    steps: Iterator[None]

    @override
    def advanced(self) -> Outcome[Option["_Work"]]:
        try:
            next(self.steps)
        except StopIteration:
            return Ok(NOTHING)
        return Ok(Some(self))


# --- [TESTS] ----------------------------------------------------------------------------


def test_late_refusal_rolls_back_attachment_and_preserves_property_group_name(extension: Extension, identity: Identity, scene: bpy.types.Scene) -> None:
    """Late operator/group refusal releases prior RNA, leaves original `PropertyGroup` unmutated, and allows subsequent registration."""
    attachment = Attachment(key="probe_settings", form=ProbeSettings, owner=bpy.types.Scene)
    pointer = identity.identifier(attachment.key)
    category, refusal = RefusingOperator.bl_idname.split(".")
    operators = getattr(bpy.ops, category)
    assert pointer not in bpy.types.Scene.bl_rna.properties

    with Registration(extension.package, (attachment, RefusingOperator)).opened() as outcome:
        refused(outcome, BlenderReason.UNREGISTERED, subject=RefusingOperator.__name__, cause=RuntimeError)

    assert pointer not in bpy.types.Scene.bl_rna.properties
    assert refusal not in dir(operators)
    assert "bl_rna" not in vars(ProbeSettings)
    assert ProbeSettings.__name__ == "ProbeSettings"

    with Registration(extension.package, (RefusingGroup,)).opened() as group_outcome:
        refused(group_outcome, BlenderReason.UNREGISTERED, subject="RefusingGroup")
    assert "bl_rna" not in vars(RefusingGroup)
    assert RefusingGroup.__name__ == "RefusingGroup"

    with Registration(extension.package, (attachment,)).opened() as enabled:
        active = settled(enabled)
        settings = settled(attachment.read(active, scene))
        assert settings.samples == 13
    assert pointer not in bpy.types.Scene.bl_rna.properties


def test_foreign_class_collision_preserves_foreign_operator(extension: Extension, identity: Identity, scene: bpy.types.Scene) -> None:
    """A foreign class collision refuses registration without unregistering or disabling the foreign operator."""
    attachment = Attachment(key="probe_settings", form=ProbeSettings, owner=bpy.types.Scene)
    pointer = identity.identifier(attachment.key)
    category, foreign = ForeignOperator.bl_idname.split(".")
    operators = getattr(bpy.ops, category)

    def unregister_foreign() -> None:
        match ForeignOperator.is_registered:
            case True:
                bpy.utils.unregister_class(ForeignOperator)
            case False:
                pass

    bpy.utils.register_class(ForeignOperator)
    with ExitStack() as cleanup:
        cleanup.callback(unregister_foreign)
        assert getattr(operators, foreign)() == {"FINISHED"}
        del scene["foreign_ran"]
        with Registration(extension.package, (attachment, ForeignOperator)).opened() as outcome:
            refused(outcome, BlenderReason.UNREGISTERED, subject=ForeignOperator.__name__)
        assert foreign in dir(operators)
        assert getattr(operators, foreign)() == {"FINISHED"}
        assert scene["foreign_ran"] is True
        assert pointer not in bpy.types.Scene.bl_rna.properties


def test_registration_refuses_cycles_without_acquiring_either_class(extension: Extension, identity: Identity) -> None:
    """A dependency cycle must leave neither class registered."""
    with Registration(extension.package, (CycleA, CycleB)).opened() as cyclic:
        refused(cyclic, BlenderReason.UNREGISTERED)

    assert all(bpy.types.PropertyGroup.bl_rna_get_subclass_py(identity.name(bpy.types.PropertyGroup, group.__name__)) is None for group in (CycleA, CycleB))


def test_resource_lifecycle_and_load_post_renewal(extension: Extension, blend_file: BlendFile) -> None:
    """`Resource` is readable only inside registration scope, invokes cleanup on exit, and runs `renewed` after `.blend` load."""
    closed: list[int] = []

    @contextmanager
    def make_state(_ident: Identity) -> Generator[int]:
        with ExitStack() as cleanup:
            cleanup.callback(closed.append, 1)
            yield 1

    state = Resource[int](made=make_state, renewed=Some(lambda value: value + 10))
    with Registration(extension.package, (state,)).opened() as outcome:
        active = settled(outcome)
        assert state[active] == 1

        blend_file.reload()
        assert state[active] == 11

    assert state.get(active) == NOTHING
    assert closed == [1]
    blend_file.open()
    assert state.get(active) == NOTHING
    assert closed == [1]


def test_handler_skips_marked_runtime_scene_and_passes_normal_scene(registered: Registered, scene: bpy.types.Scene) -> None:
    """Default `SceneHandler` scene policy skips runtime scenes bearing the extension's mark while firing for ordinary scenes."""
    seen: list[tuple[str, int]] = []

    def on_frame(target: bpy.types.Scene) -> Outcome[None]:
        seen.append((target.name, target.frame_current))
        return Ok(None)

    active = registered((SceneHandler(handlers=bpy.app.handlers.frame_change_post, body=on_frame),))
    scene.frame_set(3)
    runtime_scene = bpy.data.scenes.new("RuntimeProbe")
    with ExitStack() as cleanup:
        cleanup.callback(bpy.data.scenes.remove, runtime_scene)
        runtime_scene.is_runtime_data = True
        runtime_scene[active.manifest.id] = {"key": "probe"}
        runtime_scene.frame_set(4)
        scene.frame_set(9)
        assert seen == [(scene.name, 3), (scene.name, 9)]


def test_cli_command_decodes_base64_json_and_refuses_missing_or_corrupt_args(registered: Registered) -> None:
    """`CliCommand` decodes base64 JSON payload with trailing args, refuses empty or malformed args, and registers cleanly."""
    received: list[tuple[_Payload, tuple[str, ...]]] = []

    def runner(payload: _Payload, trailing: tuple[str, ...]) -> Outcome[int]:
        received.append((payload, trailing))
        return Ok(payload.count)

    command = CliCommand(key="probe_cli", decoder=msgspec.json.Decoder(_Payload), run=runner)
    registered((command,))

    encoded = b64encode(msgspec.json.encode(_Payload(count=7, label="ok"))).decode("ascii")
    assert settled(command.executed("probe_cli", [encoded, "--extra", "x"])) == 7
    assert received == [(_Payload(count=7, label="ok"), ("--extra", "x"))]

    refused(command.executed("probe_cli", []), Reason.ABSENT)
    refused(command.executed("probe_cli", ["!!!not-base64!!!"]), Reason.UNREADABLE)


def test_scheduler_and_telemetry_drain_bound_stalls_and_deduplicate_faults(tmp_path: Path) -> None:
    """`Scheduler` drains multi-step work synchronously in background, bounds non-progress with `BlenderReason.LOCKED`, and `Telemetry` deduplicates identical faults."""
    records: list[logging.LogRecord] = []

    class Capture(logging.Handler):
        @override
        def emit(self, record: logging.LogRecord) -> None:
            records.append(record)

    capture = Capture()
    telemetry = Telemetry("rasm_telemetry_probe", tmp_path, extension="probe", version="0.1.0")
    scheduler = Scheduler(telemetry.logged, max_background_steps=4)
    telemetry.logger.addHandler(capture)
    with ExitStack() as cleanup:
        cleanup.callback(telemetry.logger.removeHandler, capture)
        steps: list[int] = []
        expected = (3, 2, 1)
        settled(scheduler.waiting(_Work(map(steps.append, expected))))
        assert tuple(steps) == expected

        refused(scheduler.waiting(_Work(repeat(None))), BlenderReason.LOCKED)

        fault = Fault.of(Reason.INVALID, "probe", "bad input")
        assert telemetry.spanned("probe.fail", lambda: Error(fault)) == Error(fault)
        before_count = len(records)
        telemetry.logged(fault)
        telemetry.logged(fault)
        assert len(records) == before_count + 1
