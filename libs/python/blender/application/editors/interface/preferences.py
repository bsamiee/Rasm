"""Declare the extension's page in Blender's preferences."""

from collections.abc import Callable, Generator
from contextlib import contextmanager
from functools import partial
from typing import Final

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.keymaps import Keymap
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.operator import Call, Draw, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.registration.classes import Interface
from rasm.addons.registration.declarations import Declaration, Declarations, Gathering
from rasm.addons.settings.attachments import Attached, Attachment
from rasm.addons.settings.forms import scoped_form
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct, rna_definition
from rasm.editors.drawing.overlays import RedrawSignal
from rasm.editors.interface.buttons import Button
from rasm.editors.interface.data_paths import DataPath
from rasm.editors.interface.forms import fields
from rasm.editors.interface.items import Content, drawing
from rasm.editors.interface.panels import Panel
from rasm.editors.interface.properties import Property
from rasm.editors.screens.areas import EditorArea
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason, typed
from rasm.records.fields import Identifier
from rasm.records.names import label

# --- [TYPES] ----------------------------------------------------------------------------


class Preference[G: bpy.types.PropertyGroup = bpy.types.PropertyGroup]:
    """Settings of the extension that hold in every file, a panel of its preferences page with further items after them."""

    __slots__ = ("default_closed", "form", "items", "key")

    def __init__(self, *, key: Identifier, form: type[G], items: tuple[Content, ...] = (), default_closed: bool = False) -> None:
        """State the form and its key in the preferences."""
        self.key: Final = key
        self.form: Final = form
        self.items: Final = items
        self.default_closed: Final = default_closed

    @staticmethod
    def declarations(_addon: Addon, /) -> Declarations:
        """Leaves registration to the page."""
        return ()

    def read(self, addon: Addon, /) -> Outcome[G]:
        """Returns the current settings."""
        page = addon.preferences(bpy.types.AddonPreferences).to_result_with(partial(Fault.of, Reason.ABSENT, addon.package, member=self.key))
        return page.bind(lambda held: typed(self.form, held, getattr(held, self.key)))

    def path(self, name: str, /) -> DataPath:
        """Returns the path of a setting, for controls outside the page."""
        return DataPath(self.form, name, owner=lambda addon, _context: self.read(addon).to_option())


class PreferencesPage(msgspec.Struct, frozen=True, kw_only=True):
    """Page of every `Preference` the extension registers, its confirmations, shortcuts and stored settings.

    `preferences` come first in their order, the others follow as they register, and logs close the page folded. `panels` draw after the settings, and `changed` fires on an edit.
    """

    preferences: tuple[Preference[bpy.types.PropertyGroup], ...] = ()
    panels: tuple[Panel, ...] = ()
    changed: RedrawSignal = msgspec.field(default_factory=RedrawSignal)

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Settings stated first."""
        return self.preferences

    def gathered(self, addon: Addon, declared: tuple[Declaration | Gathering, ...], /) -> Declarations:
        """Builds the page over everything else the extension registers."""
        logs = Preference(key="logs", form=addon.log.preferences, default_closed=True) if addon.log.preferences is not None else None
        stated = dict.fromkeys((*self.preferences, *(row for row in declared if isinstance(row, Preference))))
        preferred = (*stated, *((logs,) if logs is not None else ()))
        body: Option[Draw[BpyStruct]] = NOTHING
        previous: object = None

        def values() -> object:
            def read(held: bpy.types.AddonPreferences) -> tuple[object, ...]:
                groups = (group for row in preferred if isinstance(group := getattr(held, row.key), bpy.types.PropertyGroup))
                return (*map(_values, groups), *(getattr(held, name) for name in flags))

            return addon.preferences(bpy.types.AddonPreferences).map(read).to_optional()

        def configured() -> Outcome[None]:
            return Ok(None) if logs is None else logs.read(addon).bind(addon.log.configure)

        def changed(_owner: BpyStruct, _context: bpy.types.Context) -> None:
            nonlocal previous
            if (current := values()) != previous:
                previous = current
                addon.log.faults(combined(configured(), self.changed.fired()).outcome)

        flags = {
            Popup.flag(row.key): bpy.props.BoolProperty(name=row.label, description=row.description, default=True, update=changed)
            for row in declared
            if isinstance(row, Operator) and isinstance(row.invoke, Popup) and row.invoke.suppressible
        }
        forms = tuple((row, *scoped_form(addon, row.form, {}, changed, scope=row.key)) for row in preferred)
        pointers = {row.key: bpy.props.PointerProperty(type=form, name=label(row.key)) for row, _, form in forms}

        def draw(holder: bpy.types.AddonPreferences, context: bpy.types.Context) -> None:
            for shown in body.to_list():
                shown(holder.layout, context, holder, addon)

        kind = type(addon.package, (bpy.types.AddonPreferences,), {"bl_idname": addon.package, "__annotations__": pointers | flags, "draw": draw})
        panels = (
            *(
                Panel(key=f"preferences_{row.key}", title=label(row.key), data=DataPath(kind, row.key), items=(*fields(form, row.key), *row.items), default_closed=row.default_closed)
                for row, _, form in forms
            ),
            *self.panels,
            *_collected(addon, kind, tuple(flags), declared),
        )

        @contextmanager
        def held() -> Generator[Outcome[None]]:
            nonlocal body

            def seeded(content: Draw[BpyStruct]) -> Outcome[None]:
                nonlocal body, previous
                body, previous = Some(content), values()
                return configured()

            try:
                yield drawing(addon, panels).bind(seeded)
            finally:
                body = NOTHING

        return (*(group for _, groups, _ in forms for group in groups), kind, show_preferences, *panels, Interface(held))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _values(struct: BpyStruct, /) -> tuple[tuple[str, object], ...]:
    def read(prop: bpy.types.Property) -> object:
        held = getattr(struct, prop.identifier)
        match prop:
            case bpy.types.PointerProperty():
                return _values(held) if isinstance(held, bpy.types.PropertyGroup) else held
            case bpy.types.CollectionProperty():
                return tuple(_values(item) if isinstance(item, bpy.types.bpy_struct) else item for item in held)
            case _:
                return Descriptor(root=type(struct), prop=prop).read(struct)

    return tuple((prop.identifier, read(prop)) for prop in rna_definition(struct).properties if prop.identifier != "rna_type")


def _collected(addon: Addon, kind: type[BpyStruct], flags: tuple[str, ...], declared: tuple[Declaration | Gathering, ...], /) -> tuple[Panel, ...]:
    """Returns the panels of confirmations, shortcuts and stored settings, leaving out one with nothing in it."""

    def shortcuts(keymap: Keymap) -> Draw[BpyStruct]:
        return lambda layout, context, data, _addon: keymap.drawn(layout, data, context)

    stores = tuple(row for row in declared if isinstance(row, Attachment))
    rows: tuple[tuple[Identifier, str, tuple[Content, ...]], ...] = (
        ("preferences_confirmations", "Confirmations", tuple(Property(DataPath(kind, name)) for name in flags)),
        ("preferences_shortcuts", "Shortcuts", tuple(shortcuts(row) for row in declared if isinstance(row, Keymap))),
        ("preferences_stored", "Stored Settings", (Button(_clearing(addon, stores)),) if stores else ()),
    )
    return tuple(Panel(key=key, title=title, items=items, default_closed=True) for key, title, items in rows if items)


def _clearing(addon: Addon, stores: tuple[Attachment, ...], /) -> Operator:
    def every[V](read: Callable[[Attached[bpy.types.PropertyGroup]], V]) -> Outcome[tuple[V, ...]]:
        return accumulated(row.bound(addon) for row in stores).map(lambda held: tuple(map(read, held)))

    def asked(_call: Call) -> Outcome[str]:
        text = bpy.app.translations.pgettext_iface("Clear settings stored on {} data-blocks")
        return every(lambda held: sum(held.stored(host) for host in held.hosts())).map(lambda counts: text.format(sum(counts)))

    @Operator.of(icon="TRASH", options=frozenset({"INTERNAL", "UNDO"}), invoke=Popup.confirm(confirm_text="Clear", icon="WARNING", message=asked))
    def clear_stored_settings(_call: Call) -> Outcome[OperatorResult]:
        """Clear the extension's settings from every data-block."""

        def cleared(counts: tuple[int, ...]) -> OperatorResult:
            text = bpy.app.translations.pgettext_rpt("Cleared settings stored on {} data-blocks")
            return Finished(reports=(("INFO", text.format(count)),)) if (count := sum(counts)) else Cancelled(reason="No data-block stores extension settings")

        return every(Attached.purged).map(cleared)

    return clear_stored_settings


@Operator.of(icon="PREFERENCES", options=frozenset())
def show_preferences(call: Call) -> Outcome[OperatorResult]:
    """Open the calling extension's preferences in Blender."""
    return EditorArea.current(call.context).bind(lambda area: area.run(bpy.ops.preferences.addon_show, {"module": call.addon.package})).map(lambda _: Finished())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Preference", "PreferencesPage", "show_preferences"]
