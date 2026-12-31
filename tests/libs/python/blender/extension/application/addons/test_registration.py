"""What registers, what is refused and what a refusal or a reload leaves behind."""

from base64 import b64encode
from contextlib import ExitStack
from typing import Annotated, override, TYPE_CHECKING

import bpy
from expression import Ok
import msgspec
import pytest

from rasm.addons.addon import Addon
from rasm.addons.drawing.text import visual_order
from rasm.addons.layout.items import Layout
from rasm.addons.lifecycle.callbacks import Handler
from rasm.addons.lifecycle.telemetry import Telemetry
from rasm.addons.menus import Append
from rasm.addons.panels import EditorRegion, Panel
from rasm.addons.registration.declarations import Registration
from rasm.addons.registration.registries import CliCommand, Translations
from rasm.addons.settings.attachments import Attachment
from rasm.blender_host.addons import Registered
from rasm.blender_host.plugin import BlendFile, Extension
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.structs import PropertyCollection
from rasm.records.faults import Outcome, Reason
from rasm.testing.outcomes import refused, settled

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class Batch(msgspec.Struct, frozen=True, kw_only=True):
    """Record a command line passes to its command."""

    count: int
    label: str


# --- [FIXTURES] -------------------------------------------------------------------------


class Sampling(bpy.types.PropertyGroup):
    """Settings a registration keeps on each scene."""

    samples: Annotated[int, bpy.props.IntProperty(default=13)]


class RefusingGroup(bpy.types.PropertyGroup):
    """Settings that raise after Blender took their class in."""

    @classmethod
    def register(cls) -> None:
        """Declines the registration."""
        raise RuntimeError("no light meter")


class CycleA(bpy.types.PropertyGroup):
    """Settings pointing at `CycleB`."""


class CycleB(bpy.types.PropertyGroup):
    """Settings pointing at `CycleA`."""


CycleA.__annotations__ = {"b": bpy.props.PointerProperty(type=CycleB)}
CycleB.__annotations__ = {"a": bpy.props.PointerProperty(type=CycleA)}


class Weight(bpy.types.PropertyGroup):
    """Number held as an item of a collection and behind a pointer."""

    weight: Annotated[float, bpy.props.FloatProperty(default=2.5)]


class Weights(bpy.types.PropertyGroup):
    """A collection and an independent pointer sharing one group."""

    entries: Annotated[PropertyCollection[Weight], bpy.props.CollectionProperty(type=Weight)]
    active: Annotated[Weight, bpy.props.PointerProperty(type=Weight)]


class Metering(bpy.types.Operator):
    """Operator some other extension registers."""

    bl_idname = "probe.meter"
    bl_label = "Meter"

    @override
    def execute(self, context: bpy.types.Context) -> "set[rna_enums.OperatorReturnItems]":
        """Marks the scene."""
        assert context.scene is not None
        context.scene["metered"] = True
        return {"FINISHED"}


class Refusing(Metering):
    """Operator that raises after Blender took its class in."""

    bl_idname = "probe.refuse"

    @classmethod
    def register(cls) -> None:
        """Declines the registration."""
        raise RuntimeError("no light meter")


# --- [TESTS] ----------------------------------------------------------------------------

# --- [REFUSALS]


def test_late_refusal_rolls_back_attachment_and_preserves_property_group_name(extension: Extension, addon: Addon, scene: bpy.types.Scene) -> None:
    """What registered before an operator or a group that refuses late goes with it, and registers again without it. The classes stay as their author wrote them."""
    attachment = Attachment(key="sampling", form=Sampling, owner=bpy.types.Scene)
    pointer = addon.identifier(attachment.key)
    category, refusal = Refusing.bl_idname.split(".")
    assert pointer not in bpy.types.Scene.bl_rna.properties

    with Registration(extension.package, (attachment, Refusing), log=Telemetry).opened() as outcome:
        refused(outcome, BlenderReason.UNREGISTERED, subject=Refusing.__name__, cause=RuntimeError)
    assert pointer not in bpy.types.Scene.bl_rna.properties
    assert refusal not in dir(getattr(bpy.ops, category))
    assert ("bl_rna" in vars(Sampling), Sampling.__name__) == (False, "Sampling")

    with Registration(extension.package, (RefusingGroup,), log=Telemetry).opened() as outcome:
        refused(outcome, BlenderReason.UNREGISTERED, subject=RefusingGroup.__name__)
    assert ("bl_rna" in vars(RefusingGroup), RefusingGroup.__name__) == (False, "RefusingGroup")

    with Registration(extension.package, (attachment,), log=Telemetry).opened() as enabled:
        assert settled(attachment.read(settled(enabled), scene)).samples == 13
    assert pointer not in bpy.types.Scene.bl_rna.properties


def test_foreign_class_collision_preserves_foreign_operator(extension: Extension, addon: Addon, scene: bpy.types.Scene) -> None:
    """The operator of another extension is refused itself, and so is a second one of its name, which Blender would unregister it for. The log says who holds the name."""
    attachment = Attachment(key="sampling", form=Sampling, owner=bpy.types.Scene)
    rival = type("Rival", (Metering,), {})
    bpy.utils.register_class(Metering)
    with ExitStack() as cleanup:
        cleanup.callback(bpy.utils.unregister_class, Metering)
        for declared, reason, subject in ((Metering, BlenderReason.UNREGISTERED, Metering.__name__), (rival, BlenderReason.TAKEN, Metering.bl_idname)):
            with Registration(extension.package, (attachment, declared), log=Telemetry).opened() as outcome:
                refused(outcome, reason, subject=subject)
            assert addon.identifier(attachment.key) not in bpy.types.Scene.bl_rna.properties
            assert settled(call_operator(Metering.bl_idname, {})) == {"FINISHED"}
            assert scene["metered"] is True
            del scene["metered"]
    assert f"{Metering.bl_idname} is taken at bpy.ops" in addon.log.path.read_text(encoding="utf-8")


def test_registration_refuses_cycles_without_acquiring_either_class(extension: Extension, addon: Addon) -> None:
    """Two groups that each hold the other leave neither registered."""
    with Registration(extension.package, (CycleA, CycleB), log=Telemetry).opened() as cyclic:
        refused(cyclic, BlenderReason.UNREGISTERED)
    assert all(bpy.types.PropertyGroup.bl_rna_get_subclass_py(addon.name(bpy.types.PropertyGroup, group.__name__)) is None for group in (CycleA, CycleB))


# --- [RELOADS]


@pytest.mark.usefixtures("addon")
def test_second_registration_of_a_package_releases_the_first(extension: Extension) -> None:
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
        registered((Append(target=imported, items=(Layout.separator(),)),))
        assert reloaded.is_extended()
        assert not imported.is_extended()


# --- [ENTRIES]


def test_a_persian_translation_draws_in_order_with_its_values(registered: Registered, monkeypatch: pytest.MonkeyPatch) -> None:
    """Blender draws letters as they are stored, so the translation reads as the ordered sentence does, each value in the place of its own field."""
    preferences = bpy.context.preferences
    assert preferences is not None
    english = "{:.1f} stops over {}"
    registered((Translations(table={"fa": {("*", english): "{:.1f} استاپ بالای {}"}}),))
    monkeypatch.setattr(preferences.view, "language", "fa_IR")
    assert bpy.app.translations.pgettext(english).format(1.5, 3) == visual_order("1.5 استاپ بالای 3")


def test_cli_command_decodes_base64_json_and_refuses_missing_or_corrupt_args(registered: Registered) -> None:
    """A command takes its record from the first argument and hands on what follows. It is refused without one, and with one it cannot read."""
    received: list[tuple[Batch, tuple[str, ...]]] = []

    def run(batch: Batch, trailing: tuple[str, ...]) -> Outcome[int]:
        received.append((batch, trailing))
        return Ok(batch.count)

    command = CliCommand(key="probe_cli", decoder=msgspec.json.Decoder(Batch), run=run)
    registered((command,))
    batch = Batch(count=7, label="ok")
    encoded = b64encode(msgspec.json.encode(batch)).decode("ascii")
    trailing = ("--extra", "x")
    assert settled(command.executed(command.key, [encoded, *trailing])) == batch.count
    assert received == [(batch, trailing)]

    refused(command.executed(command.key, []), Reason.ABSENT)
    refused(command.executed(command.key, ["!!!not-base64!!!"]), Reason.UNREADABLE)


def test_registration_acquires_both_nested_native_property_group_types(registered: Registered, scene: bpy.types.Scene, blend_file: BlendFile) -> None:
    """The items of a collection and the target of a pointer hold their own values through a file reload."""
    addon = registered((Weights,))
    group = bpy.types.PropertyGroup.bl_rna_get_subclass_py(addon.name(bpy.types.PropertyGroup, Weights.__name__))
    assert group is not None
    name = addon.identifier("weights")

    with ExitStack() as attached:
        setattr(bpy.types.Scene, name, bpy.props.PointerProperty(type=group))
        attached.callback(delattr, bpy.types.Scene, name)
        settings = getattr(scene, name)
        weights = (1.25, 4.5, 7.75)
        for weight in weights[:-1]:
            entry = settings.entries.add()
            assert entry.weight == 2.5
            entry.weight = weight
        assert settings.active.weight == 2.5
        settings.active.weight = weights[-1]

        restored = getattr(blend_file.reload(), name)
        assert (*(entry.weight for entry in restored.entries), restored.active.weight) == weights


@pytest.mark.parametrize("key", ["tools", "placement_options_of_scattered_and_painted_objects_in_an_editor"], ids=["short", "long"])
def test_a_panel_registers_in_tabs_of_any_script_whatever_the_length_of_its_key(registered: Registered, key: str) -> None:
    """Blender refuses a class name past 63 bytes, which the key of a panel and its place reach together, and each tab needs a name of its own."""
    tabs = ("Probe", "道具", "ابزار")
    panel = Panel(key=key, at=tuple(EditorRegion(space="VIEW_3D", category=tab) for tab in tabs))
    names = panel.names(registered((panel,)))
    assert tuple(getattr(bpy.types, name).bl_category for name in names) == tabs
