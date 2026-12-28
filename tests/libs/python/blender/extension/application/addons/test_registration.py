"""What registers, what is refused and what a refusal or a reload leaves behind."""

from contextlib import ExitStack
from typing import Annotated, override, TYPE_CHECKING

import bpy
from expression import Ok
import pytest

from rasm.addons.addon import Addon
from rasm.addons.drawing.text import visual_order
from rasm.addons.layout.items import separator
from rasm.addons.lifecycle.callbacks import Handler
from rasm.addons.lifecycle.telemetry import Telemetry
from rasm.addons.menus import Append
from rasm.addons.panels import EditorRegion, Panel
from rasm.addons.registration.declarations import Registration
from rasm.addons.registration.registries import Translations
from rasm.addons.settings.attachments import Attachment
from rasm.blender_host.addons import Registered
from rasm.blender_host.plugin import Extension
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.operators import call_operator, operator_type
from rasm.testing.outcomes import refused, settled

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [FIXTURES] -------------------------------------------------------------------------


class Sampling(bpy.types.PropertyGroup):
    """Settings a registration keeps on each scene."""

    samples: Annotated[int, bpy.props.IntProperty(default=13)]


class Metering(bpy.types.Operator):
    """Operator some other extension registers."""

    bl_idname = "probe.meter"
    bl_label = "Meter"

    @override
    def execute(self, context: bpy.types.Context) -> "set[rna_enums.OperatorReturnItems]":
        """Finishes without a change."""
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


def test_a_refusal_releases_what_registered_before_it(extension: Extension, addon: Addon, scene: bpy.types.Scene) -> None:
    """An operator that refuses late goes with the settings registered before it, which register again without it."""
    attachment = Attachment(key="sampling", form=Sampling, owner=bpy.types.Scene)
    with Registration(extension.package, (attachment, Refusing), log=Telemetry).opened() as outcome:
        refused(outcome, BlenderReason.UNREGISTERED, subject=Refusing.__name__, cause=RuntimeError)
    assert addon.identifier(attachment.key) not in bpy.types.Scene.bl_rna.properties
    assert operator_type(Refusing.bl_idname).is_error()

    with Registration(extension.package, (attachment,), log=Telemetry).opened() as enabled:
        assert settled(attachment.read(settled(enabled), scene)).samples == 13


def test_an_operator_name_another_extension_holds_is_refused_and_left_to_it(extension: Extension, addon: Addon) -> None:
    """Blender unregisters the operator that holds a name to make room for a second one. The refusal is in the log with its reason."""
    rival = type("Rival", (Metering,), {})
    bpy.utils.register_class(Metering)
    with ExitStack() as cleanup:
        cleanup.callback(bpy.utils.unregister_class, Metering)
        with Registration(extension.package, (rival,), log=Telemetry).opened() as outcome:
            refused(outcome, BlenderReason.TAKEN, subject=Metering.bl_idname)
        assert f"{Metering.bl_idname} is taken at bpy.ops" in addon.log.path.read_text(encoding="utf-8")
        settled(call_operator(Metering.bl_idname, {}))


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
        registered((Append(target=imported, items=(separator(),)),))
        assert reloaded.is_extended()
        assert not imported.is_extended()


# --- [TRANSLATIONS]


def test_a_persian_translation_draws_in_order_with_its_values(registered: Registered, monkeypatch: pytest.MonkeyPatch) -> None:
    """Blender draws letters as they are stored, so the translation reads as the ordered sentence does, each value in the place of its own field."""
    preferences = bpy.context.preferences
    assert preferences is not None
    english = "{:.1f} stops over {}"
    registered((Translations(table={"fa": {("*", english): "{:.1f} استاپ بالای {}"}}),))
    monkeypatch.setattr(preferences.view, "language", "fa_IR")
    assert bpy.app.translations.pgettext(english).format(1.5, 3) == visual_order("1.5 استاپ بالای 3")


# --- [NAMES]


@pytest.mark.parametrize("key", ["tools", "placement_options_of_scattered_and_painted_objects_in_an_editor"], ids=["short", "long"])
def test_a_panel_registers_in_tabs_of_any_script_whatever_the_length_of_its_key(registered: Registered, key: str) -> None:
    """Blender refuses a class name past 63 bytes, which the key of a panel and its place reach together, and each tab needs a name of its own."""
    tabs = ("Probe", "道具", "ابزار")
    panel = Panel(key=key, at=tuple(EditorRegion(space="VIEW_3D", category=tab) for tab in tabs))
    names = panel.names(registered((panel,)))
    assert tuple(getattr(bpy.types, name).bl_category for name in names) == tabs
