"""Declare the extension's page in Blender's preferences."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from functools import partial
from typing import Final

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec

from rasm.addons.commands.calls import Call
from rasm.addons.commands.dialogs import Popup, Suppressible
from rasm.addons.commands.operators import Draw, Empty, Operator
from rasm.addons.commands.results import Answer, Done, Unchanged
from rasm.addons.input.keymaps import Keymap
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.acquisitions import Tier
from rasm.addons.registration.classes import entered
from rasm.addons.registration.declarations import Acquisitions, Declaration, Gathering
from rasm.addons.registration.forms import declaring
from rasm.addons.settings.attachments import Attached, Attachment
from rasm.addons.settings.preferences import LogPreferences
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
    def acquisitions(_identity: Identity, /) -> Acquisitions:
        """Leaves registration to the page."""
        return ()

    def read(self, identity: Identity, /) -> Outcome[G]:
        """Returns the current settings."""
        page = identity.preferences(bpy.types.AddonPreferences).to_result_with(partial(Fault.of, Reason.ABSENT, identity.package, member=self.key))
        return page.bind(lambda held: typed(self.form, held, getattr(held, self.key)))

    def path(self, name: str, /) -> DataPath:
        """Returns the path of a setting, for controls outside the page."""
        return DataPath(self.form, name, owner=lambda identity, _context: self.read(identity).to_option())


class PreferencesPage(msgspec.Struct, frozen=True, kw_only=True):
    """Page of every `Preference` the extension registers, its confirmations, shortcuts and stored settings.

    `preferences` come first in their order, the others follow as they register, and logs close the page folded. `panels` draw after the settings, and `changed` fires on an edit.
    """

    preferences: tuple[Preference[bpy.types.PropertyGroup], ...] = ()
    panels: tuple[Panel, ...] = ()
    changed: RedrawSignal = msgspec.field(default_factory=RedrawSignal)

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Settings every page holds, and the ones stated first."""
        return (LOGS, *self.preferences)

    def _ordered(self, declared: tuple[Declaration | Gathering, ...], /) -> tuple[Preference[bpy.types.PropertyGroup], ...]:
        registered = (row for row in declared if isinstance(row, Preference) and row is not LOGS)
        return tuple(dict.fromkeys((*self.preferences, *registered, LOGS)))

    def gathered(self, identity: Identity, declared: tuple[Declaration | Gathering, ...], /) -> Acquisitions:
        """Builds the page over everything else the extension registers."""
        preferred = self._ordered(declared)
        body: Option[Draw[BpyStruct]] = NOTHING
        previous: object = None
        logging: object = None

        def values() -> object:
            def read(held: bpy.types.AddonPreferences) -> tuple[object, ...]:
                groups = (group for row in preferred if isinstance(group := getattr(held, row.key), bpy.types.PropertyGroup))
                return (*map(_values, groups), *(getattr(held, name) for name in flags))

            return identity.preferences(bpy.types.AddonPreferences).map(read).to_optional()

        def configured() -> Outcome[None]:
            nonlocal logging
            current = LOGS.read(identity).map(lambda held: (held.settings, held.collector))
            prior, logging = logging, current
            return current.bind(lambda held: identity.telemetry.configured(*held)) if current != prior else Ok(None)

        def changed(_owner: BpyStruct, _context: bpy.types.Context) -> None:
            nonlocal previous
            if (current := values()) != previous:
                previous = current
                identity.telemetry.faulted(combined(configured(), self.changed.fired()).outcome)

        flags = {
            Suppressible.flag(row.key): bpy.props.BoolProperty(name=row.title, description=row.description, default=True, update=changed)
            for row in declared
            if isinstance(row, Operator) and any(isinstance(form, Suppressible) for form in row.invoke.to_list())
        }
        forms = tuple((row, *declaring(identity, row.form, {}, Some(changed), scope=row.key)) for row in preferred)
        pointers = {row.key: bpy.props.PointerProperty(type=form, name=label(row.key)) for row, _, form in forms}

        def draw(holder: bpy.types.AddonPreferences, context: bpy.types.Context) -> None:
            for shown in body.to_list():
                shown(holder.layout, context, holder, identity)

        kind = type(identity.package, (bpy.types.AddonPreferences,), {"bl_idname": identity.package, "__annotations__": pointers | flags, "draw": draw})
        panels = (
            *(
                Panel(key=f"preferences_{row.key}", title=label(row.key), data=DataPath(kind, row.key), items=(*fields(form, row.key), *row.items), default_closed=row.default_closed)
                for row, _, form in forms
            ),
            *self.panels,
            *_collected(identity, kind, tuple(flags), declared),
        )

        @contextmanager
        def held() -> Generator[Outcome[None]]:
            nonlocal body

            def seeded(content: Draw[BpyStruct]) -> Outcome[None]:
                nonlocal body, previous
                body, previous = Some(content), values()
                return configured()

            with ExitStack() as stack:
                try:
                    yield entered(identity, stack, (kind,)).bind(lambda _: drawing(identity, panels)).bind(seeded)
                finally:
                    body = NOTHING

        return (*(group for _, groups, _ in forms for group in groups), show_preferences, *panels, (Tier.PREFERENCES, held()))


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


def _collected(identity: Identity, kind: type[BpyStruct], flags: tuple[str, ...], declared: tuple[Declaration | Gathering, ...], /) -> tuple[Panel, ...]:
    """Returns the panels of confirmations, shortcuts and stored settings, leaving out one with nothing in it."""

    def shortcuts(keymap: Keymap) -> Draw[BpyStruct]:
        return lambda layout, context, data, _identity: keymap.drawn(layout, data, context)

    stores = tuple(row for row in declared if isinstance(row, Attachment))
    rows: tuple[tuple[Identifier, str, tuple[Content, ...]], ...] = (
        ("preferences_confirmations", "Confirmations", tuple(Property(DataPath(kind, name)) for name in flags)),
        ("preferences_shortcuts", "Shortcuts", tuple(shortcuts(row) for row in declared if isinstance(row, Keymap))),
        ("preferences_stored", "Stored Settings", (Button(_clearing(identity, stores)),) if stores else ()),
    )
    return tuple(Panel(key=key, title=title, items=items, default_closed=True) for key, title, items in rows if items)


def _clearing(identity: Identity, stores: tuple[Attachment, ...], /) -> Operator[Empty]:
    def every[V](read: Callable[[Attached[bpy.types.PropertyGroup]], V]) -> Outcome[tuple[V, ...]]:
        return accumulated(row.bound(identity) for row in stores).map(lambda held: tuple(map(read, held)))

    def asked(_context: bpy.types.Context, _properties: Empty) -> Outcome[str]:
        text = bpy.app.translations.pgettext_iface("Clear settings stored on {} data-blocks")
        return every(lambda held: sum(held.stored(host) for host in held.hosts())).map(lambda counts: text.format(sum(counts)))

    @Operator.of(Empty, icon=Some("TRASH"), options=frozenset({"INTERNAL", "UNDO"}), invoke=Some(Popup[Empty].confirm(confirm_text="Clear", icon="WARNING", message=asked)))
    def clear_stored_settings(_call: Call[Empty]) -> Outcome[Answer]:
        """Clear the extension's settings from every data-block."""

        def cleared(counts: tuple[int, ...]) -> Answer:
            text = bpy.app.translations.pgettext_rpt("Cleared settings stored on {} data-blocks")
            return Done(notes=(("INFO", text.format(count)),)) if (count := sum(counts)) else Unchanged(reason="No data-block stores extension settings")

        return every(Attached.purged).map(cleared)

    return clear_stored_settings


@Operator.of(Empty, icon=Some("PREFERENCES"), options=frozenset())
def show_preferences(call: Call[Empty]) -> Outcome[Answer]:
    """Open the calling extension's preferences in Blender."""
    return EditorArea.current(call.context).bind(lambda area: area.run(bpy.ops.preferences.addon_show, {"module": call.identity.package})).map(lambda _: Done())


# --- [COMPOSITION] ----------------------------------------------------------------------

LOGS: Final = Preference(key="logs", form=LogPreferences, default_closed=True)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Preference", "PreferencesPage", "show_preferences"]
