"""Declare the extension's page in Blender's preferences."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from typing import ClassVar

import bpy
from expression import Ok
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.drawing.overlays import RedrawSignal
from rasm.addons.keymaps import Keymap
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.forms import properties
from rasm.addons.layout.items import Content, drawing
from rasm.addons.layout.properties import DataPath, Property
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.operator import Call, Draw, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.panels import Panel
from rasm.addons.registration.classes import Interface
from rasm.addons.registration.declarations import Declaration, Declarations, Gathering
from rasm.addons.screens.areas import EditorArea
from rasm.addons.settings.attachments import Attached, Attachment
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct, rna_definition
from rasm.records.faults import accumulated, combined, Outcome
from rasm.records.fields import Identifier
from rasm.records.names import label

# --- [TYPES] ----------------------------------------------------------------------------


@Operator.of(icon="PREFERENCES", options=frozenset())
def show_preferences(call: Call) -> Outcome[None]:
    """Open the calling extension's preferences in Blender."""
    return EditorArea.current(call.context).bind(lambda area: area.run(bpy.ops.preferences.addon_show, {"module": call.addon.package})).map(lambda _: None)


class PreferencesPage(msgspec.Struct, frozen=True, kw_only=True):
    """Preferences of the extension: every attachment on `bpy.types.AddonPreferences`, then confirmations, shortcuts and stored settings.

    `preferences` come first in their order, the others follow as they register, and logs close the page folded. `panels` draw after the settings, and `changed` fires on an edit.
    `show` is the operator opening the page, for a button or shortcut.
    """

    show: ClassVar[Operator] = show_preferences

    preferences: tuple[Attachment[bpy.types.PropertyGroup], ...] = ()
    panels: tuple[Panel, ...] = ()
    changed: RedrawSignal = msgspec.field(default_factory=RedrawSignal)

    @property
    def prerequisites(self) -> tuple[Attachment[bpy.types.PropertyGroup], ...]:
        """Settings stated first."""
        return self.preferences

    @contextmanager
    def gathered(self, addon: Addon, declared: tuple[Declaration | Gathering, ...], /) -> Generator[Declarations]:
        """Builds the page over everything else the extension registers."""
        logs = None if addon.log.preferences is None else Attachment(key="logs", form=addon.log.preferences, owner=bpy.types.AddonPreferences)
        stated = dict.fromkeys(row for row in (*self.preferences, *declared) if isinstance(row, Attachment) and issubclass(row.owner, bpy.types.AddonPreferences))
        preferred = {addon.identifier(row.key): row for row in (*stated, *((logs,) if logs is not None else ()))}
        body: Draw[BpyStruct] | None = None
        previous: object = None

        def values() -> object:
            def read(held: bpy.types.AddonPreferences) -> tuple[object, ...]:
                groups = (group for name in preferred if isinstance(group := getattr(held, name), bpy.types.PropertyGroup))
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

        def draw(holder: bpy.types.AddonPreferences, context: bpy.types.Context) -> None:
            if body is not None:
                body(holder.layout, context, holder, addon)

        @contextmanager
        def held() -> Generator[Outcome[None]]:
            nonlocal body, previous
            body, previous = drawing(addon, panels), values()
            try:
                yield configured()
            finally:
                body = None

        with ExitStack() as stack:
            forms = {name: row.scoped(addon, stack, changed) for name, row in preferred.items()}
            pointers = {name: bpy.props.PointerProperty(type=form, name=label(preferred[name].key)) for name, (_, form) in forms.items()}
            kind = type(addon.package, (bpy.types.AddonPreferences,), {"bl_idname": addon.package, "__annotations__": pointers | flags, "draw": draw})
            panels = (
                *(
                    Panel(key=f"preferences_{row.key}", title=label(row.key), data=DataPath(kind, name), items=(*properties(forms[name][1]), *row.items), default_closed=row is logs)
                    for name, row in preferred.items()
                ),
                *self.panels,
                *_collected(addon, kind, tuple(flags), declared),
            )
            yield (*(group for groups, _ in forms.values() for group in groups), kind, show_preferences, *panels, Interface(held))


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
    stores = tuple(row for row in declared if isinstance(row, Attachment) and not issubclass(row.owner, bpy.types.AddonPreferences))
    rows: tuple[tuple[Identifier, str, tuple[Content, ...]], ...] = (
        ("preferences_confirmations", "Confirmations", tuple(Property(DataPath(kind, name)) for name in flags)),
        ("preferences_shortcuts", "Shortcuts", tuple(row.editors for row in declared if isinstance(row, Keymap))),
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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PreferencesPage"]
