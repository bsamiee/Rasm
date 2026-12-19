"""Native panels, popovers, and extension preferences."""

from collections.abc import Callable, Generator, Iterable
from contextlib import contextmanager, ExitStack
from functools import partial
import re
from typing import Final, Generic, Literal, Protocol, TYPE_CHECKING, TypeVar

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, paired, Reason, typed
from rasm.records.fields import label

from ...commands.invocations import Popup, Suppressible
from ...commands.keymaps import Keymap
from ...commands.operators import Answer, Call, Done, Empty, Operator, Unchanged
from ...commands.placements import idname, Placement, PopupKind, PopupTarget
from ...data.lifecycle.acquisitions import Classes, Tier
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions, Declaration, entered, Gathering
from ...data.rna.conditions import Condition, satisfied
from ...data.rna.descriptors import Descriptor, Scalar
from ...data.rna.paths import rna_definition, Struct
from ...data.rna.properties import declaring
from ...settings.attachments import Attached, Attachment
from ...settings.preferences import LogPreferences
from ..drawing.handlers import Signal
from ..layout.members import Member
from ..layout.rows import layout_method, native_row, Opens, OperatorButton, Property, realized, RowContent, RowDraw
from ..layout.sections import field_rows, Section, SectionDraws, sections_in
from ..resources.icons import Icon
from ..screens.areas import Located

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

    type PanelIcon = rna_enums.IconItems | int | None

# --- [TYPES] ----------------------------------------------------------------------------

type FixedPlacement = Beside | Child | EditorRegion
type PanelOption = Literal["HIDE_HEADER", "HEADER_LAYOUT_EXPAND", "INSTANCED"]
G_co = TypeVar("G_co", bound=bpy.types.PropertyGroup, covariant=True, default=bpy.types.PropertyGroup)


class PanelAnchor(Protocol):
    """Editor location declared by a registered stock panel class."""

    @property
    def __name__(self) -> str:
        """Name used to derive a copy's key."""
        ...

    @property
    def bl_space_type(self) -> str:
        """Editor owning the panel."""
        ...

    @property
    def bl_region_type(self) -> str:
        """Region owning the panel."""
        ...


# --- [MODELS] ---------------------------------------------------------------------------


class Beside(msgspec.Struct, frozen=True):
    """Place alongside a stock panel in its editor, region, and tab."""

    panel: PanelAnchor | type[bpy.types.Panel]

    def members(self) -> dict[str, object]:
        """Read native placement and ordering from the neighboring panel."""
        return {
            "bl_space_type": self.panel.bl_space_type,
            "bl_region_type": self.panel.bl_region_type,
            **{member: getattr(self.panel, member) for member in ("bl_context", "bl_category", "bl_order") if hasattr(self.panel, member)},
        }


class Child(msgspec.Struct, frozen=True, kw_only=True):
    """Place under a native parent panel."""

    parent: PanelAnchor | type[bpy.types.Panel]

    def members(self) -> dict[str, object]:
        """Read placement and the registered parent identifier."""
        return {"bl_space_type": self.parent.bl_space_type, "bl_region_type": self.parent.bl_region_type, "bl_parent_id": rna_definition(self.parent).identifier}


class EditorRegion(msgspec.Struct, frozen=True, kw_only=True):
    """Place in any native editor region, with optional context and tab."""

    space: "rna_enums.SpaceTypeItems"
    region: "rna_enums.RegionTypeItems"
    context: str = ""
    category: str = ""

    def members(self) -> dict[str, object]:
        """Supply the native editor, region, context, and tab."""
        return {"bl_space_type": self.space, "bl_region_type": self.region, "bl_context": self.context, "bl_category": self.category}

    def popovers(self) -> RowDraw:
        """Draw native popover buttons for the panels in this region and category."""
        return native_row(lambda layout: layout.popover_group(self.space, self.region, self.context, self.category))


class Sidebar(EditorRegion, frozen=True, kw_only=True):
    """Place in a sidebar tab with an optional native icon."""

    category: str
    region: Literal["UI"] = "UI"
    icon: "PanelIcon" = None


POPOVER: Final = EditorRegion(space="TOPBAR", region="HEADER")


class PanelCopy(msgspec.Struct, frozen=True, kw_only=True):
    """Another placement of a panel, with its own condition and optional explicit key."""

    at: FixedPlacement
    condition: Option[Condition] = NOTHING
    key: Key | None = None


class Panel(msgspec.Struct, frozen=True, kw_only=True):
    """A section, its native child panels, and optional copies in other editors."""

    section: Section
    at: FixedPlacement = POPOVER
    condition: Option[Condition] = NOTHING
    copies: tuple[PanelCopy, ...] = ()
    children: tuple[Section, ...] = ()
    options: frozenset[PanelOption] = frozenset()
    units: Option[int] = NOTHING
    icon: "PanelIcon" = None
    order: int | None = None

    def target(self, copy: PanelCopy | None = None) -> PopupTarget:
        """Identify the primary panel or a copy for native controls."""
        match copy:
            case None:
                return PopupTarget(self.section.key, PopupKind.PANEL)
            case PanelCopy(at=at, key=key):
                return PopupTarget(f"{self.section.key}_{key if key is not None else _suffix(at)}", PopupKind.PANEL)

    def popup(self, *, keep_open: bool = True, auto_keymap: bool = False, copy: PanelCopy | None = None) -> Placement:
        """Open the chosen panel with native popup lifetime and accelerators."""
        return Placement(self.target(copy), {"keep_open": keep_open, "auto_keymap": auto_keymap})

    def popover(self, *, icon: Option[Icon] = NOTHING, copy: PanelCopy | None = None, **keywords: Scalar) -> Opens:
        """Draw a native opener for the primary panel or a copy."""
        return Opens(target=self.target(copy), icon=icon, keywords=keywords)

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Acquire section content and register every panel placement."""
        sections = (self.section, *self.children)
        return (*sections, *_store_popovers(sections), (Tier.INTERFACE, Classes(build=partial(self._classes, identity, sections))))

    def _classes(self, identity: Identity, sections: tuple[Section, ...]) -> Outcome[tuple[type, ...]]:
        def placed(draws: tuple[SectionDraws, ...], at: FixedPlacement, condition: Option[Condition], target: PopupTarget) -> tuple[type[bpy.types.Panel], ...]:
            name = idname(identity, target)
            location = {**at.members(), "bl_owner_id": identity.package, **({"bl_order": self.order} if self.order is not None else {})}
            icon = at.icon if isinstance(at, Sidebar) and self.icon is None else self.icon
            match icon:
                case str():
                    icon_members = {"bl_icon": icon}
                case int():
                    icon_members = {"bl_icon_value": icon}
                case _:
                    icon_members = {}
            parent = {**location, **self.units.map(lambda width: {"bl_ui_units_x": width}).default_value({}), **icon_members}
            return (
                _panel_class(self.section, draws[0], name, parent, self.options, condition),
                *(_panel_class(child, draw, identity.name(bpy.types.Panel, f"{target.target}_{child.key}"), {**location, "bl_parent_id": name}) for child, draw in zip(self.children, draws[1:])),
            )

        return accumulated(section.realized(identity) for section in sections).map(
            lambda draws: (*placed(draws, self.at, self.condition, self.target()), *(cls for copy in self.copies for cls in placed(draws, copy.at, copy.condition, self.target(copy))))
        )


class Preference(msgspec.Struct, Generic[G_co], frozen=True, kw_only=True):  # ruff: ignore[non-pep695-generic-class]
    """A keyed form hosted by extension preferences."""

    key: Key
    form: type[G_co]
    rows: tuple[RowContent, ...] = ()

    @staticmethod
    def acquisitions(_identity: Identity, /) -> Acquisitions:
        """Leave form registration to the preferences page."""
        return ()

    def read(self, identity: Identity, /) -> Outcome[G_co]:
        """Read the form held under its key in the current extension preferences."""
        return (
            identity
            .preferences(bpy.types.AddonPreferences)
            .to_result_with(lambda: Fault.of(Reason.ABSENT, identity.package, member=self.key))
            .bind(lambda held: typed(self.form, held, getattr(held, self.key)))
        )


LOGS: Final = Preference(key="logs", form=LogPreferences)


class PreferencesPage(msgspec.Struct, frozen=True, kw_only=True):
    """Native add-on preference forms, shortcuts, confirmations, and stored settings."""

    preferences: tuple[Preference[bpy.types.PropertyGroup], ...] = ()
    sections: tuple[Section, ...] = ()
    changed: Signal = msgspec.field(default_factory=Signal)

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
                .map(lambda held: (*(_values(group) for row in preferred if isinstance(group := getattr(held, row.key), bpy.types.PropertyGroup)), *(getattr(held, name) for name in flags)))
                .to_optional()
            )

        def changed(_owner: Struct, _context: bpy.types.Context) -> None:
            nonlocal previous, logging
            if (current := snapshot()) != previous:
                current_log = LOGS.read(identity).map(lambda held: (held.settings, held.collector))
                configured = current_log.bind(lambda held: identity.telemetry.configured(*held)) if current_log != logging else Ok(None)
                previous, logging = current, current_log
                identity.telemetry.faulted(paired(configured, self.changed.fired()))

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
            *((Section(key="preferences_stored", title=Some("Stored Settings"), rows=(OperatorButton(target=_clear_settings(identity, stores)),)),) if stores else ()),
        )

        @contextmanager
        def prepared() -> Generator[Outcome[None]]:
            nonlocal body

            def seeded(draw: RowDraw) -> Outcome[None]:
                nonlocal body, previous, logging
                body, previous = Some(draw), snapshot()
                levels = LOGS.read(identity).map(lambda held: (held.settings, held.collector))
                logging = levels
                return levels.bind(lambda held: identity.telemetry.configured(*held))

            try:
                with ExitStack() as stack:
                    yield entered(identity, stack, (kind,)).bind(lambda _: realized(sections, identity)).bind(seeded)
            finally:
                body = NOTHING

        groups = tuple(group for _, (scoped, _) in forms for group in scoped)
        return (*groups, show_preferences, *sections, *_store_popovers(sections), (Tier.PREFERENCES, prepared()))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _suffix(at: FixedPlacement) -> str:
    match at:
        case Beside(panel=stock) | Child(parent=stock):
            text = stock.__name__
        case Sidebar(space=space, category=category):
            text = f"{space} {category}"
        case EditorRegion(space=space, region=region, category=category, context=context):
            text = f"{space} {region} {category} {context}"
    return "_".join(re.findall(r"[a-z0-9]+", text.lower()))


def _store_popovers(sections: Iterable[Section]) -> tuple[Panel, ...]:
    return tuple(Panel(section=popover) for section in sections_in(sections) for popover in section.popover.to_list())


def _panel_class(
    section: Section, draws: SectionDraws, name: str, members: dict[str, object], options: frozenset[PanelOption] = frozenset(), condition: Option[Condition] = NOTHING
) -> type[bpy.types.Panel]:
    def poll(_cls: type[bpy.types.Panel], context: bpy.types.Context) -> bool:
        return satisfied(condition, context) and draws.present(context)

    return type(
        name,
        (bpy.types.Panel,),
        {
            **members,
            "bl_idname": name,
            "bl_label": section.label,
            **({"bl_description": section.description} if section.description is not None else {}),
            "bl_translation_context": section.translation_context,
            "bl_options": set(options) if section.opened else {*options, "DEFAULT_CLOSED"},
            "poll": classmethod(poll),
            "draw": layout_method(draws.draw),
            **{member: layout_method(draw) for member, shown in (("draw_header", draws.draw_header), ("draw_header_preset", draws.draw_header_preset)) for draw in shown.to_list()},
        },
    )


def _values(struct: Struct) -> tuple[tuple[str, object], ...]:
    def read(prop: bpy.types.Property) -> object:
        name = prop.identifier
        match prop, getattr(struct, name):
            case bpy.types.PointerProperty(), bpy.types.PropertyGroup() as held:
                return _values(held)
            case bpy.types.PointerProperty(), held:
                return held
            case bpy.types.CollectionProperty(), items:
                return tuple(_values(item) if isinstance(item, bpy.types.bpy_struct) else item for item in items)
            case _:
                return Descriptor.located(struct, (name,)).map(lambda found: found[1].read(found[0])).default_value(None)

    return tuple((prop.identifier, read(prop)) for prop in rna_definition(struct).properties if prop.identifier != "rna_type")


def _clear_settings(identity: Identity, stores: tuple[Attachment, ...]) -> Operator[Empty]:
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
    return Located.current(call.context).bind(lambda located: located.run(bpy.ops.preferences.addon_show, {"module": call.identity.package})).map(lambda _: Done())
