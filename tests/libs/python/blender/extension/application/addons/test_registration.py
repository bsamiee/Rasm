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
import pytest

from rasm.addons.addon import Addon
from rasm.addons.layout.items import separator
from rasm.addons.lifecycle.callbacks import Handler
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.lifecycle.scheduler import Scheduler, WorkStep
from rasm.addons.lifecycle.telemetry import Telemetry
from rasm.addons.menus import Append
from rasm.addons.panels import EditorRegion, Panel
from rasm.addons.registration.declarations import Registration
from rasm.addons.registration.registries import CliCommand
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


def test_late_refusal_rolls_back_attachment_and_preserves_property_group_name(extension: Extension, addon: Addon, scene: bpy.types.Scene) -> None:
    """Late operator/group refusal releases prior RNA, leaves original `PropertyGroup` unmutated, and allows subsequent registration."""
    attachment = Attachment(key="probe_settings", form=ProbeSettings, owner=bpy.types.Scene)
    pointer = addon.identifier(attachment.key)
    category, refusal = RefusingOperator.bl_idname.split(".")
    operators = getattr(bpy.ops, category)
    assert pointer not in bpy.types.Scene.bl_rna.properties

    with Registration(extension.package, (attachment, RefusingOperator), log=Telemetry).opened() as outcome:
        refused(outcome, BlenderReason.UNREGISTERED, subject=RefusingOperator.__name__, cause=RuntimeError)

    assert pointer not in bpy.types.Scene.bl_rna.properties
    assert refusal not in dir(operators)
    assert "bl_rna" not in vars(ProbeSettings)
    assert ProbeSettings.__name__ == "ProbeSettings"

    with Registration(extension.package, (RefusingGroup,), log=Telemetry).opened() as group_outcome:
        refused(group_outcome, BlenderReason.UNREGISTERED, subject="RefusingGroup")
    assert "bl_rna" not in vars(RefusingGroup)
    assert RefusingGroup.__name__ == "RefusingGroup"

    with Registration(extension.package, (attachment,), log=Telemetry).opened() as enabled:
        active = settled(enabled)
        settings = settled(attachment.read(active, scene))
        assert settings.samples == 13
    assert pointer not in bpy.types.Scene.bl_rna.properties


def test_foreign_class_collision_preserves_foreign_operator(extension: Extension, addon: Addon, scene: bpy.types.Scene) -> None:
    """A foreign class collision refuses registration, names the holder in the log, and leaves the foreign operator as it was."""
    attachment = Attachment(key="probe_settings", form=ProbeSettings, owner=bpy.types.Scene)
    pointer = addon.identifier(attachment.key)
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
        with Registration(extension.package, (attachment, ForeignOperator), log=Telemetry).opened() as outcome:
            refused(outcome, BlenderReason.TAKEN, subject=ForeignOperator.bl_idname)
        assert f"{ForeignOperator.bl_idname} is taken at bpy.ops" in addon.log.path.read_text(encoding="utf-8")
        assert foreign in dir(operators)
        assert getattr(operators, foreign)() == {"FINISHED"}
        assert scene["foreign_ran"] is True
        assert pointer not in bpy.types.Scene.bl_rna.properties


def test_second_registration_of_a_package_releases_the_first(extension: Extension, addon: Addon) -> None:  # ruff: ignore[unused-function-parameter]
    """Reload Scripts builds a new `Registration`, whose `unregister` has to release what the one before it registered."""
    event = bpy.app.handlers.save_post
    before = tuple(event)
    first, second = (Registration(extension.package, (Handler(event, lambda: Ok(None)),)) for _ in range(2))
    with ExitStack() as cleanup:
        cleanup.callback(first.unregister)
        first.register()
        assert len(event) == len(before) + 1
        second.unregister()
        assert tuple(event) == before


def test_items_reach_the_menu_reload_scripts_registered(registered: Registered) -> None:
    """Items added to a menu class imported before Reload Scripts draw in the class registered under its name since."""
    members = {"bl_label": "Reloaded", "draw": lambda _self, _context: None}
    imported, reloaded = (type("PROBE_MT_reloaded", (bpy.types.Menu,), members) for _ in range(2))
    with ExitStack() as cleanup:
        bpy.utils.register_class(reloaded)
        cleanup.callback(bpy.utils.unregister_class, reloaded)
        registered((Append(target=imported, items=(separator(),)),))
        assert reloaded.is_extended()
        assert not imported.is_extended()


def test_panel_with_a_name_past_blenders_limit_registers(registered: Registered) -> None:
    """Blender refuses a class name past 63 bytes, which the key of a panel and its place reach together."""
    key = "placement_options_of_scattered_and_painted_objects_in_an_editor"
    addon = registered((Panel(key=key, at=(EditorRegion(space="VIEW_3D", category="Probe"),)),))
    name = addon.name(bpy.types.Panel, key)
    assert len(name.encode()) <= 63
    assert "_PT_" in name
    assert hasattr(bpy.types, name)


def test_registration_refuses_cycles_without_acquiring_either_class(extension: Extension, addon: Addon) -> None:
    """A dependency cycle must leave neither class registered."""
    with Registration(extension.package, (CycleA, CycleB), log=Telemetry).opened() as cyclic:
        refused(cyclic, BlenderReason.UNREGISTERED)

    assert all(bpy.types.PropertyGroup.bl_rna_get_subclass_py(addon.name(bpy.types.PropertyGroup, group.__name__)) is None for group in (CycleA, CycleB))


def test_resource_lifecycle_and_load_post_renewal(extension: Extension, blend_file: BlendFile) -> None:
    """`Resource` is readable only inside registration scope, invokes cleanup on exit, and runs `renewed` after `.blend` load."""
    closed: list[int] = []

    @contextmanager
    def make_state(_ident: Addon) -> Generator[int]:
        with ExitStack() as cleanup:
            cleanup.callback(closed.append, 1)
            yield 1

    state = Resource[int](made=make_state, renewed=lambda value: value + 10)
    with Registration(extension.package, (state,), log=Telemetry).opened() as outcome:
        active = settled(outcome)
        assert state[active] == 1

        blend_file.reload()
        assert state[active] == 11

    assert state.get(active) == NOTHING
    assert closed == [1]
    blend_file.open()
    assert state.get(active) == NOTHING
    assert closed == [1]


def test_handler_skips_runtime_scenes_of_every_extension(registered: Registered, scene: bpy.types.Scene) -> None:
    """`Handler` passes over a scene another extension keeps as runtime data and fires for the scenes of the file."""
    seen: list[tuple[str, int]] = []

    def on_frame(target: bpy.types.Scene) -> Outcome[None]:
        seen.append((target.name, target.frame_current))
        return Ok(None)

    registered((Handler(bpy.app.handlers.frame_change_post, on_frame),))
    scene.frame_set(3)
    runtime_scene = bpy.data.scenes.new("RuntimeProbe")
    with ExitStack() as cleanup:
        cleanup.callback(bpy.data.scenes.remove, runtime_scene)
        runtime_scene.is_runtime_data = True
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


def test_offline_command_logs_in_the_trace_it_was_started_in(addon: Addon, monkeypatch: pytest.MonkeyPatch) -> None:
    """Workers of one render on several machines share its trace, also on a machine that may not go online."""
    trace_id = "0af7651916cd43dd8448eb211c80319c"
    monkeypatch.setenv("TRACEPARENT", f"00-{trace_id}-b7ad6b7169203331-01")
    assert not bpy.app.online_access
    with addon.log.commanded("probe_worker"):
        settled(addon.log.traced("probe", lambda: Ok(addon.log.logger.info("Worked"))))
        path = addon.log.path
    entries = map(msgspec.json.decode, path.read_bytes().splitlines())
    assert [entry["trace_id"] for entry in entries if entry["body"] == "Worked"] == [trace_id]


def test_scheduler_and_telemetry_drain_bound_stalls_and_deduplicate_faults(tmp_path: Path) -> None:
    """`Scheduler` drains multi-step work synchronously in background, bounds non-progress with `BlenderReason.LOCKED`, and `Telemetry` deduplicates identical faults."""
    records: list[logging.LogRecord] = []

    class Capture(logging.Handler):
        @override
        def emit(self, record: logging.LogRecord) -> None:
            records.append(record)

    capture = Capture()
    telemetry = Telemetry("rasm_telemetry_probe", tmp_path, service="probe", version="0.1.0")
    scheduler = Scheduler(telemetry.record, max_background_steps=4)
    telemetry.logger.addHandler(capture)
    with ExitStack() as cleanup:
        cleanup.callback(telemetry.logger.removeHandler, capture)
        steps: list[int] = []
        expected = (3, 2, 1)
        settled(scheduler.run(_Work(map(steps.append, expected)), later=True))
        assert tuple(steps) == expected

        refused(scheduler.run(_Work(repeat(None)), later=True), BlenderReason.LOCKED)

        fault = Fault.of(Reason.INVALID, "probe", "bad input")
        assert telemetry.traced("probe.fail", lambda: Error(fault)) == Error(fault)
        before_count = len(records)
        telemetry.record(fault)
        telemetry.record(fault)
        assert len(records) == before_count + 1
