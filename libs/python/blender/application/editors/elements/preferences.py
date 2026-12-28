"""Add-on preference forms, shortcuts and stored settings."""

from collections.abc import Callable, Generator
from contextlib import contextmanager
from typing import Final

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.keymaps import Keymap
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.registration.classes import Interface
from rasm.addons.registration.declarations import Declaration, Declarations, Gathering
from rasm.addons.settings.attachments import Attached, Attachment
from rasm.addons.settings.forms import scoped_form
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct, rna_definition
from rasm.editors.drawing.overlays import RedrawSignal
from rasm.editors.elements.panels import section_popovers
from rasm.editors.layout.buttons import OperatorButton
from rasm.editors.layout.controls import Property
from rasm.editors.layout.members import Member
from rasm.editors.layout.rows import realized, RowContent, RowDraw
from rasm.editors.layout.sections import field_rows, Section
from rasm.editors.screens.areas import EditorArea
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason, typed
from rasm.records.fields import Identifier
from rasm.records.names import label

# --- [TYPES] ----------------------------------------------------------------------------


class Preference[G: bpy.types.PropertyGroup = bpy.types.PropertyGroup]:
    """A keyed form hosted by extension preferences."""

    __slots__ = ("form", "key", "rows")

    def __init__(self, *, key: Identifier, form: type[G], rows: tuple[RowContent, ...] = ()) -> None:
        """Declare a property group and its controls."""
        self.key: Final = key
        self.form: Final = form
        self.rows: Final = rows

    @staticmethod
    def declarations(_addon: Addon, /) -> Declarations:
        """Leave form registration to the preferences page."""
        return ()

    def read(self, addon: Addon, /) -> Outcome[G]:
        """Read the form held under its key in the current extension preferences."""
        return (
            addon
            .preferences(bpy.types.AddonPreferences)
            .to_result_with(lambda: Fault.of(Reason.ABSENT, addon.package, member=self.key))
            .bind(lambda held: typed(self.form, held, getattr(held, self.key)))
        )


class PreferencesPage(msgspec.Struct, frozen=True, kw_only=True):
    """Native add-on preference forms, shortcuts, confirmations, and stored settings."""

    preferences: tuple[Preference[bpy.types.PropertyGroup], ...] = ()
    sections: tuple[Section, ...] = ()
    changed: RedrawSignal = msgspec.field(default_factory=RedrawSignal)

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Declare the forms the page states itself."""
        return self.preferences

    def gathered(self, addon: Addon, declared: tuple[Declaration | Gathering, ...], /) -> Declarations:
        """Gather forms, shortcuts, confirmation settings, and stored settings into one page."""
        logs = Preference(key="logs", form=addon.log.preferences) if addon.log.preferences is not None else None
        preferred = (*((logs,) if logs is not None else ()), *(row for row in declared if isinstance(row, Preference)))
        stores = tuple(row for row in declared if isinstance(row, Attachment))
        body: Option[RowDraw] = NOTHING
        previous: object = None

        def snapshot() -> object:
            return (
                addon
                .preferences(bpy.types.AddonPreferences)
                .map(lambda held: (*(preference_values(group) for row in preferred if isinstance(group := getattr(held, row.key), bpy.types.PropertyGroup)), *(getattr(held, name) for name in flags)))
                .to_optional()
            )

        def configured() -> Outcome[None]:
            return Ok(None) if logs is None else logs.read(addon).bind(addon.log.configure)

        def changed(_owner: BpyStruct, _context: bpy.types.Context) -> None:
            nonlocal previous
            if (current := snapshot()) != previous:
                previous = current
                addon.log.faults(combined(configured(), self.changed.fired()).outcome)

        flags = {
            Popup.flag(row.key): bpy.props.BoolProperty(name=row.label, description=row.description, default=True, update=changed)
            for row in declared
            if isinstance(row, Operator) and isinstance(row.invoke, Popup) and row.invoke.suppressible
        }
        forms = tuple((row, scoped_form(addon, row.form, {}, changed, scope=row.key)) for row in preferred)
        pointers = {row.key: bpy.props.PointerProperty(type=form, name=label(row.key)) for row, (_, form) in forms}

        def draw(holder: bpy.types.AddonPreferences, context: bpy.types.Context) -> None:
            holder.layout.use_property_split, holder.layout.use_property_decorate = True, False
            for shown in body.to_list():
                shown(holder.layout, holder, context)

        kind = type(addon.package, (bpy.types.AddonPreferences,), {"bl_idname": addon.package, "__annotations__": pointers | flags, "draw": draw})
        sections = (
            *(
                Section(key=f"preferences_{row.key}", title=Some(label(row.key)), holder=Some(Member(root=kind, path=(row.key,))), rows=(*field_rows(form, row.key), *row.rows))
                for row, (_, form) in forms
            ),
            *self.sections,
            *((Section(key="preferences_confirmations", title=Some("Confirmations"), rows=tuple(Property(target=Member(root=kind, path=(name,))) for name in flags)),) if flags else ()),
            *((Section(key="preferences_shortcuts", title=Some("Shortcuts"), rows=shortcuts),) if (shortcuts := tuple(row.drawn for row in declared if isinstance(row, Keymap))) else ()),
            *((Section(key="preferences_stored", title=Some("Stored Settings"), rows=(OperatorButton(target=clear_settings(addon, stores)),)),) if stores else ()),
        )

        @contextmanager
        def prepared() -> Generator[Outcome[None]]:
            nonlocal body

            def seeded(draw: RowDraw) -> Outcome[None]:
                nonlocal body, previous
                body, previous = Some(draw), snapshot()
                return configured()

            try:
                yield realized(sections, addon).bind(seeded)
            finally:
                body = NOTHING

        groups = tuple(group for _, (scoped, _) in forms for group in scoped)
        return (*groups, kind, show_preferences, *sections, *section_popovers(sections), Interface(prepared))


# --- [OPERATIONS] -----------------------------------------------------------------------


def preference_values(struct: BpyStruct) -> tuple[tuple[str, object], ...]:
    def read(prop: bpy.types.Property) -> object:
        name = prop.identifier
        match prop:
            case bpy.types.PointerProperty():
                held = getattr(struct, name)
                return preference_values(held) if isinstance(held, bpy.types.PropertyGroup) else held
            case bpy.types.CollectionProperty():
                return tuple(preference_values(item) if isinstance(item, bpy.types.bpy_struct) else item for item in getattr(struct, name))
            case _:
                return Descriptor(root=type(struct), prop=prop).read(struct)

    return tuple((prop.identifier, read(prop)) for prop in rna_definition(struct).properties if prop.identifier != "rna_type")


def clear_settings(addon: Addon, stores: tuple[Attachment, ...]) -> Operator:
    def attached[V](read: Callable[[Attached[bpy.types.PropertyGroup]], V]) -> Outcome[tuple[V, ...]]:
        return accumulated(row.bound(addon) for row in stores).map(lambda held: tuple(map(read, held)))

    @Operator.of(
        icon="TRASH",
        options=frozenset({"INTERNAL", "UNDO"}),
        invoke=Popup.confirm(
            confirm_text="Clear",
            icon="WARNING",
            message=lambda _call: attached(lambda held: sum(held.stored(host) for host in held.hosts())).map(
                lambda counts: bpy.app.translations.pgettext_iface("Clear settings stored on {} data-blocks").format(sum(counts))
            ),
        ),
    )
    def clear_stored_settings(_call: Call) -> Outcome[OperatorResult]:
        return attached(Attached.purged).map(
            lambda counts: (
                Finished(reports=(("INFO", bpy.app.translations.pgettext_rpt("Cleared settings stored on {} data-blocks").format(count)),))
                if (count := sum(counts))
                else Cancelled(reason="No data-block stores extension settings")
            )
        )

    return clear_stored_settings


@Operator.of(icon="PREFERENCES", options=frozenset())
def show_preferences(call: Call) -> Outcome[OperatorResult]:
    """Open the calling extension's preferences in Blender."""
    return EditorArea.current(call.context).bind(lambda located: located.run(bpy.ops.preferences.addon_show, {"module": call.addon.package})).map(lambda _: Finished())


# --- [COMPOSITION] ----------------------------------------------------------------------


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Preference", "PreferencesPage", "show_preferences"]
