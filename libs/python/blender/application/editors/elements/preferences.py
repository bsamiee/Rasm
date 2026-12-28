"""Add-on preference forms, shortcuts and stored settings."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from typing import Final

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec

from rasm.addons.commands.calls import Call
from rasm.addons.commands.dialogs import Popup, Suppressible
from rasm.addons.commands.operators import Empty, Operator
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
    def acquisitions(_identity: Identity, /) -> Acquisitions:
        """Leave form registration to the preferences page."""
        return ()

    def read(self, identity: Identity, /) -> Outcome[G]:
        """Read the form held under its key in the current extension preferences."""
        return (
            identity
            .preferences(bpy.types.AddonPreferences)
            .to_result_with(lambda: Fault.of(Reason.ABSENT, identity.package, member=self.key))
            .bind(lambda held: typed(self.form, held, getattr(held, self.key)))
        )


class PreferencesPage(msgspec.Struct, frozen=True, kw_only=True):
    """Native add-on preference forms, shortcuts, confirmations, and stored settings."""

    preferences: tuple[Preference[bpy.types.PropertyGroup], ...] = ()
    sections: tuple[Section, ...] = ()
    changed: RedrawSignal = msgspec.field(default_factory=RedrawSignal)

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Declare log preferences and any additional forms."""
        return (LOGS, *self.preferences)

    def gathered(self, identity: Identity, declared: tuple[Declaration | Gathering, ...], /) -> Acquisitions:
        """Gather forms, shortcuts, confirmation settings, and stored settings into one page."""
        preferred = tuple(row for row in declared if isinstance(row, Preference))
        stores = tuple(row for row in declared if isinstance(row, Attachment))
        body: Option[RowDraw] = NOTHING
        previous: object = None
        logging: object = None

        def snapshot() -> object:
            return (
                identity
                .preferences(bpy.types.AddonPreferences)
                .map(lambda held: (*(preference_values(group) for row in preferred if isinstance(group := getattr(held, row.key), bpy.types.PropertyGroup)), *(getattr(held, name) for name in flags)))
                .to_optional()
            )

        def configured() -> Outcome[None]:
            nonlocal logging
            current = LOGS.read(identity).map(lambda held: (held.settings, held.collector))
            prior, logging = logging, current
            return current.bind(lambda held: identity.telemetry.configured(*held)) if current != prior else Ok(None)

        def changed(_owner: BpyStruct, _context: bpy.types.Context) -> None:
            nonlocal previous
            if (current := snapshot()) != previous:
                previous = current
                identity.telemetry.faulted(combined(configured(), self.changed.fired()).outcome)

        flags = {
            Suppressible.flag(row.key): bpy.props.BoolProperty(name=row.title, description=row.description, default=True, update=changed)
            for row in declared
            if isinstance(row, Operator) and any(isinstance(form, Suppressible) for form in row.invoke.to_list())
        }
        forms = tuple((row, declaring(identity, row.form, {}, Some(changed), scope=row.key)) for row in preferred)
        pointers = {row.key: bpy.props.PointerProperty(type=form, name=label(row.key)) for row, (_, form) in forms}

        def draw(holder: bpy.types.AddonPreferences, context: bpy.types.Context) -> None:
            holder.layout.use_property_split, holder.layout.use_property_decorate = True, False
            for shown in body.to_list():
                shown(holder.layout, holder, context)

        kind = type(identity.package, (bpy.types.AddonPreferences,), {"bl_idname": identity.package, "__annotations__": pointers | flags, "draw": draw})
        sections = (
            *(
                Section(key=f"preferences_{row.key}", title=Some(label(row.key)), holder=Some(Member(root=kind, path=(row.key,))), rows=(*field_rows(form, row.key), *row.rows))
                for row, (_, form) in forms
            ),
            *self.sections,
            *((Section(key="preferences_confirmations", title=Some("Confirmations"), rows=tuple(Property(target=Member(root=kind, path=(name,))) for name in flags)),) if flags else ()),
            *((Section(key="preferences_shortcuts", title=Some("Shortcuts"), rows=shortcuts),) if (shortcuts := tuple(row.drawn for row in declared if isinstance(row, Keymap))) else ()),
            *((Section(key="preferences_stored", title=Some("Stored Settings"), rows=(OperatorButton(target=clear_settings(identity, stores)),)),) if stores else ()),
        )

        @contextmanager
        def prepared() -> Generator[Outcome[None]]:
            nonlocal body

            def seeded(draw: RowDraw) -> Outcome[None]:
                nonlocal body, previous
                body, previous = Some(draw), snapshot()
                return configured()

            with ExitStack() as stack:
                try:
                    yield entered(identity, stack, (kind,)).bind(lambda _: realized(sections, identity)).bind(seeded)
                finally:
                    body = NOTHING

        groups = tuple(group for _, (scoped, _) in forms for group in scoped)
        return (*groups, show_preferences, *sections, *section_popovers(sections), (Tier.PREFERENCES, prepared()))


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


def clear_settings(identity: Identity, stores: tuple[Attachment, ...]) -> Operator[Empty]:
    def attached[V](read: Callable[[Attached[bpy.types.PropertyGroup]], V]) -> Outcome[tuple[V, ...]]:
        return accumulated(row.bound(identity) for row in stores).map(lambda held: tuple(map(read, held)))

    @Operator.of(
        Empty,
        icon=Some("TRASH"),
        options=frozenset({"INTERNAL", "UNDO"}),
        invoke=Some(
            Popup[Empty].confirm(
                confirm_text="Clear",
                icon="WARNING",
                message=lambda *_: attached(lambda held: sum(held.stored(host) for host in held.hosts())).map(
                    lambda counts: bpy.app.translations.pgettext_iface("Clear settings stored on {} data-blocks").format(sum(counts))
                ),
            )
        ),
    )
    def clear_stored_settings(_call: Call[Empty]) -> Outcome[Answer]:
        return attached(Attached.purged).map(
            lambda counts: (
                Done(notes=(("INFO", bpy.app.translations.pgettext_rpt("Cleared settings stored on {} data-blocks").format(count)),))
                if (count := sum(counts))
                else Unchanged(reason="No data-block stores extension settings")
            )
        )

    return clear_stored_settings


@Operator.of(Empty, icon=Some("PREFERENCES"), options=frozenset())
def show_preferences(call: Call[Empty]) -> Outcome[Answer]:
    """Open the calling extension's preferences in Blender."""
    return EditorArea.current(call.context).bind(lambda located: located.run(bpy.ops.preferences.addon_show, {"module": call.identity.package})).map(lambda _: Done())


# --- [COMPOSITION] ----------------------------------------------------------------------

LOGS: Final = Preference(key="logs", form=LogPreferences)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Preference", "PreferencesPage", "show_preferences"]
