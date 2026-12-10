"""Extension registration refusal rollback, PropertyGroup topo-sort, Resource renewal, Handler scene policy, CliCommand, Identity naming, and Reports."""

from collections.abc import Generator
from contextlib import contextmanager
import logging
from pathlib import Path
from types import ModuleType
from typing import Annotated, override, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, Some
import msgspec
import pytest
from rasm_blender_testing.plugin import Registered

from rasm_extension.data import CliCommand, Handler, Identity, Pending, Refusal, Registration, Reports, Resource
from rasm_extension.settings import Attachment
from rasm_records import Fault, Outcome, Reason
from rasm_rendering import argument
from rasm_testing import refused, settled

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [MODELS] ---------------------------------------------------------------------------


class ProbeSettings(bpy.types.PropertyGroup):
    """Scene state scoped to extension registration."""

    samples: Annotated[int, bpy.props.IntProperty(name="Samples", default=13)]


class LeafGroup(bpy.types.PropertyGroup):
    """Nested property group target registered before its parent."""

    weight: Annotated[float, bpy.props.FloatProperty(default=2.5)]


class ParentGroup(bpy.types.PropertyGroup):
    """Property group referencing `LeafGroup` via pointer."""

    leaf: Annotated[LeafGroup, bpy.props.PointerProperty(type=LeafGroup)]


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
    """Property group whose `register` hook raises so `__name__` restoration can be verified."""

    @classmethod
    def register(cls) -> None:
        """Declines registration after temporary rename."""
        raise RuntimeError("group refused")


class _Payload(msgspec.Struct, frozen=True):
    """CLI payload decoded from base64 JSON."""

    count: int
    label: str


class _StepQueue(Pending):
    """Multi-step pending request verifying synchronous background draining."""

    __slots__ = ("log", "remaining")

    def __init__(self, remaining: int, log: list[int]) -> None:
        self.remaining = remaining
        self.log = log

    def advanced(self) -> Outcome[Option["_StepQueue"]]:
        """Records remaining count and yields next step until zero."""
        self.log.append(self.remaining)
        return Ok(Some(_StepQueue(self.remaining - 1, self.log))) if self.remaining > 1 else Ok(NOTHING)


# --- [OPERATIONS] -----------------------------------------------------------------------


def test_late_refusal_rolls_back_attachment_and_restores_property_group_name(addon: ModuleType, identity: Identity, scene: bpy.types.Scene) -> None:
    """Late operator/group registration refusal releases prior RNA, cleans `bl_rna`, restores `PropertyGroup.__name__`, and allows subsequent registration."""
    attachment = Attachment(key="probe_settings", form=ProbeSettings, owner=bpy.types.Scene)
    pointer = identity.identifier(attachment.key)
    category, refusal = RefusingOperator.bl_idname.split(".")
    operators = getattr(bpy.ops, category)
    assert pointer not in bpy.types.Scene.bl_rna.properties

    with Registration(addon.__name__, (attachment, RefusingOperator)).opened() as outcome:
        faults = refused(outcome, Refusal.UNREGISTERED, subject=RefusingOperator.__name__)
        assert isinstance(faults[0].cause, RuntimeError)
        assert str(faults[0].cause) == "refused by registration hook"

    assert pointer not in bpy.types.Scene.bl_rna.properties
    assert refusal not in dir(operators)
    assert "bl_rna" not in vars(ProbeSettings)
    assert ProbeSettings.__name__ == "ProbeSettings"

    with Registration(addon.__name__, (RefusingGroup,)).opened() as group_outcome:
        refused(group_outcome, Refusal.UNREGISTERED, subject="RefusingGroup")
    assert RefusingGroup.__name__ == "RefusingGroup"
    assert "bl_rna" not in vars(RefusingGroup)

    with Registration(addon.__name__, (attachment,)).opened() as enabled:
        active = settled(enabled)
        settings = settled(attachment.read(active, scene))
        assert settings.samples == 13
    assert pointer not in bpy.types.Scene.bl_rna.properties


def test_foreign_class_collision_preserves_foreign_operator(addon: ModuleType, identity: Identity, scene: bpy.types.Scene) -> None:
    """A foreign class collision refuses registration without unregistering or disabling the foreign operator."""
    attachment = Attachment(key="probe_settings", form=ProbeSettings, owner=bpy.types.Scene)
    pointer = identity.identifier(attachment.key)
    category, foreign = ForeignOperator.bl_idname.split(".")
    operators = getattr(bpy.ops, category)

    bpy.utils.register_class(ForeignOperator)
    try:
        assert getattr(operators, foreign)() == {"FINISHED"}
        del scene["foreign_ran"]
        with Registration(addon.__name__, (attachment, ForeignOperator)).opened() as outcome:
            refused(outcome, Refusal.UNREGISTERED, subject=ForeignOperator.__name__)
        assert foreign in dir(operators)
        assert getattr(operators, foreign)() == {"FINISHED"}
        assert scene["foreign_ran"] is True
        assert pointer not in bpy.types.Scene.bl_rna.properties
    finally:
        if ForeignOperator.is_registered:
            bpy.utils.unregister_class(ForeignOperator)


def test_tier_bands_acquire_in_order_and_unwind_in_exact_reverse(addon: ModuleType) -> None:
    """`Registration` acquires out-of-order host classes and resources in band order (`GROUPS -> RESOURCES -> OPERATORS -> INTERFACE`) and unwinds them in exact reverse."""
    events: list[tuple[str, str]] = []

    def tracked(label: str, base: type, attrs: dict[str, object] = {}) -> type:
        return type(
            f"Tracked{label.title()}",
            (base,),
            {**attrs, "register": classmethod(lambda _cls: events.append(("acquire", label))), "unregister": classmethod(lambda _cls: events.append(("release", label)))},
        )

    group = tracked("group", bpy.types.PropertyGroup)
    operator = tracked("operator", bpy.types.Operator, {"bl_idname": "rasmtest.tracked_order", "bl_label": "Tracked order", "execute": lambda _self, _ctx: {"FINISHED"}})
    panel = tracked("panel", bpy.types.Panel, {"bl_idname": "RASM_PT_tracked_order", "bl_label": "Tracked panel", "bl_space_type": "VIEW_3D", "bl_region_type": "UI", "draw": lambda _self, _ctx: None})

    @contextmanager
    def tracked_resource(_identity: Identity) -> Generator[int]:
        events.append(("acquire", "resource"))
        try:
            yield 1
        finally:
            events.append(("release", "resource"))

    with Registration(addon.__name__, (panel, operator, group, Resource[int](made=tracked_resource))).opened() as outcome:
        settled(outcome)
        expected = ["group", "resource", "operator", "panel"]
        assert [name for action, name in events if action == "acquire"] == expected
    assert [name for action, name in events if action == "release"] == list(reversed(expected))


def test_property_group_topological_sort_and_cycle_refusal(addon: ModuleType, registered: Registered) -> None:
    """Parent `PropertyGroup` pointing to `LeafGroup` registers cleanly even when declared parent-first, while cyclic groups refuse `UNREGISTERED`."""
    registered((ParentGroup, LeafGroup))
    assert "bl_rna" in vars(LeafGroup)
    assert "bl_rna" in vars(ParentGroup)
    assert ParentGroup.__name__ == "ParentGroup"
    assert LeafGroup.__name__ == "LeafGroup"

    with Registration(addon.__name__, (CycleA, CycleB)).opened() as cyclic:
        refused(cyclic, Refusal.UNREGISTERED)


def test_resource_lifecycle_and_load_post_renewal(addon: ModuleType, tmp_path: Path) -> None:
    """`Resource` is readable only inside registration scope, invokes cleanup on exit, and runs `renewed` after `.blend` load."""
    closed: list[int] = []

    @contextmanager
    def make_state(_ident: Identity) -> Generator[int]:
        try:
            yield 1
        finally:
            closed.append(1)

    state = Resource[int](made=make_state, renewed=Some(lambda value: value + 10))
    with Registration(addon.__name__, (state,)).opened() as outcome:
        active = settled(outcome)
        assert state[active] == 1
        assert state.get(active) == Some(1)

        blend = tmp_path / "renew.blend"
        assert bpy.ops.wm.save_as_mainfile(filepath=str(blend)) == {"FINISHED"}
        assert bpy.ops.wm.open_mainfile(filepath=str(blend)) == {"FINISHED"}
        assert state[active] == 11

    assert state.get(active) == NOTHING
    assert closed == [1]


def test_handler_skips_marked_runtime_scene_and_passes_normal_scene(registered: Registered, scene: bpy.types.Scene) -> None:
    """Default `Handler` scene policy skips runtime scenes bearing the extension's mark while firing for ordinary scenes."""
    seen: list[str] = []

    def on_frame(target: bpy.types.Scene) -> Outcome[None]:
        seen.append(target.name)
        return Ok(None)

    active = registered((Handler(handlers=bpy.app.handlers.frame_change_post, body=on_frame),))
    scene.frame_set(3)
    assert seen == [scene.name]

    runtime_scene = bpy.data.scenes.new("RuntimeProbe")
    try:
        runtime_scene.is_runtime_data = True
        runtime_scene[active.manifest.id] = {"key": "probe"}
        runtime_scene.frame_set(4)
        assert seen == [scene.name]
    finally:
        bpy.data.scenes.remove(runtime_scene)


def test_cli_command_decodes_base64_json_and_refuses_missing_or_corrupt_args(registered: Registered) -> None:
    """`CliCommand` decodes base64 JSON payload with trailing args, refuses empty or malformed args, and registers cleanly."""
    received: list[tuple[_Payload, tuple[str, ...]]] = []

    def runner(payload: _Payload, trailing: tuple[str, ...]) -> Outcome[int]:
        received.append((payload, trailing))
        return Ok(payload.count)

    command = CliCommand(key="probe_cli", decoder=msgspec.json.Decoder(_Payload), run=runner)
    registered((command,))

    encoded = argument(_Payload(count=7, label="ok"))
    assert settled(command.executed("probe_cli", [encoded, "--extra", "x"])) == 7
    assert received == [(_Payload(count=7, label="ok"), ("--extra", "x"))]

    refused(command.executed("probe_cli", []), Reason.ABSENT)
    refused(command.executed("probe_cli", ["!!!not-base64!!!"]), Reason.UNREADABLE)


def test_identity_render_engine_name_respects_31_byte_limit_and_hashes_overflow(identity: Identity) -> None:
    """Short `RenderEngine` names use `{ID}_{KEY}` under 31 bytes; long keys fall back to deterministic 27-byte base32 UUID5."""
    short = identity.name(bpy.types.RenderEngine, "ok")
    assert short == f"{identity.manifest.id.upper()}_OK"
    assert len(short.encode("ascii")) < 31

    long_name = identity.name(bpy.types.RenderEngine, "very_long_engine_identifier_past_limit")
    assert long_name.startswith("_")
    assert len(long_name.encode("ascii")) < 31
    assert long_name == identity.name(bpy.types.RenderEngine, "very_long_engine_identifier_past_limit")
    assert long_name != identity.name(bpy.types.RenderEngine, "very_long_engine_identifier_different")


def test_reports_drains_pending_synchronously_in_background_and_deduplicates_faults(tmp_path: Path) -> None:
    """In background mode `Reports.waiting` drains multi-step `Pending` requests synchronously, and `spanned`/`logged` preserve errors without duplicating identical logs."""
    records: list[logging.LogRecord] = []

    class Capture(logging.Handler):
        @override
        def emit(self, record: logging.LogRecord) -> None:
            records.append(record)

    capture = Capture()
    isolated = Reports("rasm_reports_probe", tmp_path, extension="probe", version="0.1.0")
    isolated.logger.addHandler(capture)
    try:
        steps: list[int] = []
        isolated.waiting(_StepQueue(3, steps))
        assert steps == [3, 2, 1]

        fault = Fault.of(Reason.INVALID, "probe", "bad input")
        assert isolated.spanned("probe.fail", lambda: Error(fault)) == Error(fault)
        isolated.logged(fault)
        isolated.logged(fault)
        assert len(records) == 1
    finally:
        isolated.logger.removeHandler(capture)


@pytest.mark.parametrize(
    "base, key, infix",
    [(bpy.types.Panel, "main", "_PT_"), (bpy.types.Menu, "main", "_MT_"), (bpy.types.UIList, "main", "_UL_"), (bpy.types.Operator, "main", "."), (bpy.types.PropertyGroup, "main", "_")],
)
def test_identity_name_formats_host_conventions(identity: Identity, base: type[bpy.types.bpy_struct], key: str, infix: str) -> None:
    """`Identity.name` formats each Blender base type with its canonical infix."""
    generated = identity.name(base, key)
    assert infix in generated
    assert generated.endswith(key)
    assert identity.owns(identity.identifier(key)) is True
