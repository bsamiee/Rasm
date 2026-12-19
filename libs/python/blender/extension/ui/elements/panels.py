"""Panels an extension registers, Blender 5.4 panel icons and header options, and diff-guarded add-on preferences."""

from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import contextmanager, ExitStack
from functools import partial
import re
from typing import Final, Generic, Literal, Protocol, Self, TYPE_CHECKING, TypeVar

import bpy
from expression import NOTHING, Ok, Option, Some
from expression.collections import seq
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, paired, Reason, typed
from rasm.records.fields import label

from ...commands.invocations import Popup, Suppressible
from ...commands.keymaps import Keymap
from ...commands.operators import Answer, Call, Done, Empty, Operator, Unchanged
from ...data.lifecycle.acquisitions import Classes, Tier
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions, Declaration, entered, Gathering
from ...data.rna.conditions import Condition, satisfied
from ...data.rna.descriptors import Descriptor
from ...data.rna.paths import rna_definition, Struct
from ...data.rna.properties import declaring
from ...settings.attachments import Attached, Attachment
from ...settings.preferences import LogPreferences
from ..drawing.handlers import Signal
from ..layout.members import Member
from ..layout.rows import layout_method, OperatorButton, Property, realized, RowContent, RowDraw
from ..layout.sections import field_rows, Section, SectionDraws, sections_in
from ..screens.areas import Located

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class PanelType(Protocol):
    """Stock or extension panel class exposing Blender placement attributes without importing private `_bpy_types`."""

    @property
    def __name__(self) -> str:
        """Python class name of the panel."""
        ...

    @property
    def bl_space_type(self) -> str:
        """Space type hosting the panel."""
        ...

    @property
    def bl_region_type(self) -> str:
        """Region type hosting the panel."""
        ...

    @property
    def bl_rna(self) -> bpy.types.Struct:
        """RNA struct definition of the panel."""
        ...


type FixedPlacement = Beside | Child | Sidebar | EditorRegion
type PanelOption = Literal["HIDE_HEADER", "HEADER_LAYOUT_EXPAND", "INSTANCED"]
G_co = TypeVar("G_co", bound=bpy.types.PropertyGroup, covariant=True, default=bpy.types.PropertyGroup)

# --- [MODELS] ---------------------------------------------------------------------------

# --- [PLACEMENT]


class Beside(msgspec.Struct, frozen=True):
    """Place of a stock panel: its editor and region, with the Properties tab or Sidebar tab it declares."""

    panel: PanelType | type[bpy.types.Panel]

    def members(self) -> dict[str, object]:
        """Copies the stock panel's editor, region, tab placement, and declared order."""
        declared = self.panel
        return {
            "bl_space_type": declared.bl_space_type,
            "bl_region_type": declared.bl_region_type,
            **{member: getattr(declared, member) for member in ("bl_context", "bl_category", "bl_order") if hasattr(declared, member)},
        }


class Child(msgspec.Struct, frozen=True, kw_only=True):
    """Place under a stock parent panel, which draws its children whatever their category."""

    parent: PanelType | type[bpy.types.Panel]

    def members(self) -> dict[str, object]:
        """Copies the parent's editor and region and names it as parent."""
        parent = self.parent
        return {"bl_space_type": parent.bl_space_type, "bl_region_type": parent.bl_region_type, "bl_parent_id": rna_definition(parent).identifier}


class Sidebar(msgspec.Struct, frozen=True, kw_only=True):
    """Extension sidebar tab of an editor with optional Blender 5.4 `bl_icon` or `bl_icon_value`."""

    space: "rna_enums.SpaceTypeItems"
    category: str
    icon: "Option[rna_enums.IconItems]" = NOTHING
    icon_value: Option[int] = NOTHING

    def members(self) -> dict[str, object]:
        """Places the panel in the tab with optional 5.4 icon overrides."""
        return {
            "bl_space_type": self.space,
            "bl_region_type": "UI",
            "bl_category": self.category,
            **self.icon.map(lambda icon: {"bl_icon": icon}).default_value({}),
            **self.icon_value.map(lambda value: {"bl_icon_value": value}).default_value({}),
        }


class EditorRegion(msgspec.Struct, frozen=True, kw_only=True):
    """Editor region laying out panels with no tab."""

    space: "rna_enums.SpaceTypeItems"
    region: "rna_enums.RegionTypeItems"

    def members(self) -> dict[str, object]:
        """Places the panel in the region."""
        return {"bl_space_type": self.space, "bl_region_type": self.region}


class PanelCopy(msgspec.Struct, frozen=True, kw_only=True):
    """Further placement registering its own copy of the panel, with its own poll condition."""

    at: FixedPlacement
    condition: Option[Condition] = NOTHING


# --- [PANELS]


class Panel(msgspec.Struct, frozen=True, kw_only=True):
    """Section registered as a panel at its placement and copies, supporting Blender 5.4 `bl_icon`, `bl_icon_value`, and `HEADER_LAYOUT_EXPAND`."""

    section: Section
    at: FixedPlacement
    condition: Option[Condition] = NOTHING
    copies: tuple[PanelCopy, ...] = ()
    children: tuple[Section, ...] = ()
    options: frozenset[PanelOption] = frozenset()
    units: Option[int] = NOTHING
    icon: "Option[rna_enums.IconItems]" = NOTHING
    icon_value: Option[int] = NOTHING

    @classmethod
    def popovers(cls, rows: Iterable[object]) -> tuple[Self, ...]:
        """Returns a popover panel per store values popover the rows' sections reach."""
        return tuple(cls(section=popover, at=POPOVER) for section in sections_in(rows) for popover in section.popover.to_list())

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns the sections, a popover panel per values popover they reach, and the panel classes of every placement."""
        roots = (self.section, *self.children)
        return (*roots, *Panel.popovers(roots), (Tier.INTERFACE, Classes(build=partial(displayed, self, identity))))


# --- [PREFERENCES]


class Preference(msgspec.Struct, Generic[G_co], frozen=True, kw_only=True):  # ruff: ignore[non-pep695-generic-class]
    """Form group a row keeps on its extension's add-on preferences under its key."""

    key: Key
    form: type[G_co]
    rows: tuple[RowContent, ...] = ()

    @staticmethod
    def acquisitions(_identity: Identity, /) -> Acquisitions:
        """Acquires nothing of its own, the preferences page gathering it."""
        return ()

    def read(self, identity: Identity, /) -> Outcome[G_co]:
        """Returns the group the extension's add-on preferences hold under the key, absent fault while none is registered."""
        return (
            identity
            .preferences(bpy.types.AddonPreferences)
            .to_result_with(lambda: Fault.of(Reason.ABSENT, identity.package, member=self.key))
            .bind(lambda held: typed(self.form, held, getattr(held, self.key)))
        )


LOGS: Final = Preference(key="logs", form=LogPreferences)


class PreferencesPage(msgspec.Struct, frozen=True, kw_only=True):
    """Add-on preferences page over declared preferences and sections with diff-guarded change notifications."""

    preferences: tuple[Preference[bpy.types.PropertyGroup], ...] = ()
    sections: tuple[Section, ...] = ()
    changed: Signal = msgspec.field(default_factory=Signal)

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Preferences the page declares, the extension's log preference first."""
        return (LOGS, *self.preferences)

    @contextmanager
    def gathered(self, identity: Identity, declared: tuple[Declaration | Gathering, ...], /) -> Generator[Acquisitions]:
        """Holds diff-guarded preference callbacks while preferences class, commands, sections, and value popovers register."""
        asks = tuple(row for row in declared if isinstance(row, Operator) and any(isinstance(form, Suppressible) for form in row.invoke.to_list()))
        bindings = tuple(row for row in declared if isinstance(row, Keymap))
        stores = tuple(row for row in declared if isinstance(row, Attachment))
        preferred = tuple(row for row in declared if isinstance(row, Preference))

        def attached[V](read: Callable[[Attached[bpy.types.PropertyGroup]], V]) -> Outcome[tuple[V, ...]]:
            return accumulated(row.bound(identity) for row in stores).map(lambda held: tuple(map(read, held)))

        def clear_stored_settings(_call: Call[Empty]) -> Outcome[Answer]:
            """Resets extension settings stored on data-blocks to defaults."""
            return attached(Attached.purged).map(
                lambda counts: (
                    Done(notes=(("INFO", bpy.app.translations.pgettext_rpt("Cleared settings stored on {} data-blocks").format(count)),))
                    if (count := sum(counts))
                    else Unchanged(reason="No data-block stores extension settings")
                )
            )

        confirmation = Popup[Empty](
            partial(bpy.types.WindowManager.invoke_confirm, confirm_text="Clear", icon="WARNING"),
            message=Some(
                lambda *_: attached(lambda held: sum(held.stored(host) for host in held.hosts())).map(
                    lambda counts: bpy.app.translations.pgettext_iface("Clear settings stored on {} data-blocks").format(sum(counts))
                )
            ),
        )
        clear = Operator.of(Empty, icon=Some("TRASH"), options=frozenset({"INTERNAL", "UNDO"}), invoke=Some(confirmation))(clear_stored_settings)

        flag_names = tuple(Suppressible.flag(row.key) for row in asks)
        last_state: list[object] = [None]
        last_log: list[object] = [None]

        def snapshot_preferences() -> object:
            def read_struct(struct: Struct) -> tuple[tuple[str, object], ...]:
                def read_prop(prop: bpy.types.Property) -> object:
                    match prop:
                        case bpy.types.PointerProperty():
                            target = getattr(struct, prop.identifier, None)
                            return read_struct(target) if isinstance(target, bpy.types.PropertyGroup) else target
                        case bpy.types.CollectionProperty():
                            items = getattr(struct, prop.identifier, ())
                            return tuple(read_struct(item) if isinstance(item, bpy.types.bpy_struct) else item for item in items)
                        case _:
                            return Descriptor.located(struct, (prop.identifier,)).map(lambda found: found[1].read(found[0])).default_value(None)

                return tuple((prop.identifier, read_prop(prop)) for prop in rna_definition(struct).properties if prop.identifier != "rna_type")

            def read_all(held: bpy.types.AddonPreferences) -> tuple[object, ...]:
                group_values = tuple((row.key, read_struct(group)) for row in preferred for group in (getattr(held, row.key),) if isinstance(group, bpy.types.PropertyGroup))
                flag_values = tuple((name, getattr(held, name)) for name in flag_names)
                return (group_values, flag_values)

            return identity.preferences(bpy.types.AddonPreferences).map(read_all).to_optional()

        def log_signature() -> object:
            return LOGS.read(identity).to_option().map(lambda held: (held.settings, held.collector)).to_optional()

        def logging() -> Outcome[None]:
            return LOGS.read(identity).bind(lambda held: identity.telemetry.configured(held.settings, held.collector))

        def changed(_owner: Struct, _context: bpy.types.Context) -> None:
            current = snapshot_preferences()
            if current == last_state[0]:
                return
            last_state[0] = current
            current_log = log_signature()
            reconfigured = logging() if current_log != last_log[0] else Ok(None)
            last_log[0] = current_log
            identity.telemetry.faulted(paired(reconfigured, self.changed.fired()))

        flags = {Suppressible.flag(row.key): bpy.props.BoolProperty(name=row.title, description=row.description, default=True, update=changed) for row in asks}
        bodies: list[RowDraw] = []

        def draw(holder: bpy.types.AddonPreferences, context: bpy.types.Context) -> None:
            layout = holder.layout
            layout.use_property_split, layout.use_property_decorate = True, False
            seq.iter(lambda body: body(layout, holder, context))(bodies)

        forms = tuple((row, declaring(identity, row.form, {}, Some(changed), scope=row.key)) for row in preferred)
        pointers = {row.key: bpy.props.PointerProperty(type=form, name=label(row.key)) for row, (_, form) in forms}
        kind = type(identity.package, (bpy.types.AddonPreferences,), {"bl_idname": identity.package, "__annotations__": {**pointers, **flags}, "draw": draw})

        def sections(owner: type[bpy.types.AddonPreferences]) -> tuple[Section, ...]:
            return (
                *(
                    Section(key=f"preferences_{row.key}", title=Some(label(row.key)), holder=Some(Member(root=owner, path=(row.key,))), rows=(*field_rows(form, row.key), *row.rows))
                    for row, (_, form) in forms
                ),
                *self.sections,
                *((Section(key="preferences_confirmations", title=Some("Confirmations"), rows=tuple(Property(target=Member(root=owner, path=(ask,))) for ask in flags)),) if flags else ()),
                *((Section(key="preferences_shortcuts", title=Some("Shortcuts"), rows=tuple(binding.drawn for binding in bindings)),) if bindings else ()),
                *((Section(key="preferences_stored", title=Some("Stored Settings"), rows=(OperatorButton(target=clear),)),) if stores else ()),
            )

        @contextmanager
        def prepared() -> Generator[Outcome[None]]:
            def registered(_: None) -> Outcome[RowDraw]:
                return (
                    identity
                    .preferences(bpy.types.AddonPreferences)
                    .to_result_with(lambda: Fault.of(Reason.ABSENT, identity.package, member="registered preferences"))
                    .bind(lambda held: realized(sections(type(held)), identity))
                )

            def seeded(_: None) -> Outcome[None]:
                last_state[0] = snapshot_preferences()
                last_log[0] = log_signature()
                return logging()

            with ExitStack() as stack:
                stack.callback(bodies.clear)
                yield entered(identity, stack, (kind,)).bind(registered).map(bodies.append).bind(seeded)

        groups, declared_sections = tuple(group for _, (scoped, _) in forms for group in scoped), sections(kind)
        yield (*groups, show_preferences, *((clear,) if stores else ()), *declared_sections, *Panel.popovers(declared_sections), (Tier.PREFERENCES, prepared()))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [REGISTRATION]


def displayed(panel: Panel, identity: Identity) -> Outcome[tuple[type, ...]]:
    """Builds the panel classes of every placement once the sections realize."""

    def slug(at: FixedPlacement) -> str:
        """Returns a copy's key suffix in lowercase snake case."""
        match at:
            case Beside(panel=stock) | Child(parent=stock):
                text = stock.__name__
            case Sidebar(space=space, category=named) | EditorRegion(space=space, region=named):
                text = f"{space} {named}"
        return "_".join(match.group() for match in re.finditer(r"[a-z0-9]+", text.lower()))

    def classed(section: Section, draws: SectionDraws, name: str, members: Mapping[str, object], options: frozenset[str], condition: Option[Condition]) -> type[bpy.types.Panel]:
        """Builds a panel class over the section's draws, polled by the condition and whether the context reaches the section's holder."""

        def poll(_cls: type[bpy.types.Panel], context: bpy.types.Context) -> bool:
            return satisfied(condition, context) and draws.present(context)

        headers = {member: layout_method(draw) for member, shown in (("draw_header", draws.draw_header), ("draw_header_preset", draws.draw_header_preset)) for draw in shown.to_list()}
        return type(
            name,
            (bpy.types.Panel,),
            {
                **members,
                "bl_idname": name,
                "bl_label": section.label,
                **({"bl_description": section.description} if section.description is not None else {}),
                "bl_translation_context": section.translation_context,
                "bl_options": {*options, *(() if section.opened else ("DEFAULT_CLOSED",))},
                "poll": classmethod(poll),
                "draw": layout_method(draws.draw),
                **headers,
            },
        )

    def placed(draws: tuple[SectionDraws, tuple[SectionDraws, ...]], stem: str, at: FixedPlacement, condition: Option[Condition]) -> tuple[type[bpy.types.Panel], ...]:
        """Builds the panel at its native placement, then its child panels in declaration order."""
        top, children = draws
        placing = {**at.members(), "bl_owner_id": identity.package}
        parent = {
            **placing,
            **panel.units.map(lambda width: {"bl_ui_units_x": width}).default_value({}),
            **panel.icon.map(lambda icon: {"bl_icon": icon}).default_value({}),
            **panel.icon_value.map(lambda value: {"bl_icon_value": value}).default_value({}),
        }
        name = identity.name(bpy.types.Panel, stem)
        return (
            classed(panel.section, top, name, parent, panel.options, condition),
            *(classed(child, each, identity.name(bpy.types.Panel, f"{stem}_{child.key}"), {**placing, "bl_parent_id": name}, frozenset(), NOTHING) for child, each in zip(panel.children, children)),
        )

    sites = ((panel.section.key, panel.at, panel.condition), *((f"{panel.section.key}_{slug(copy.at)}", copy.at, copy.condition) for copy in panel.copies))
    drawn = paired(panel.section.realized(identity), accumulated(child.realized(identity) for child in panel.children))
    return drawn.map(lambda draws: tuple(cls for stem, at, condition in sites for cls in placed(draws, stem, at, condition)))


# --- [PREFERENCES]


@Operator.of(Empty, icon=Some("PREFERENCES"), options=frozenset())
def show_preferences(call: Call[Empty]) -> Outcome[Answer]:
    """Opens extension preferences from context window and area."""
    return Located.current(call.context).bind(lambda located: located.run(bpy.ops.preferences.addon_show, {"module": call.identity.package})).map(lambda _: Done())


# --- [COMPOSITION] ----------------------------------------------------------------------

POPOVER: Final = EditorRegion(space="TOPBAR", region="HEADER")

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["POPOVER", "Beside", "Child", "EditorRegion", "FixedPlacement", "Panel", "PanelCopy", "PanelOption", "PanelType", "Preference", "PreferencesPage", "Sidebar", "show_preferences"]
