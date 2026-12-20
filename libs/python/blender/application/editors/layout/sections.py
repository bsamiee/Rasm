"""Sections drawn as panels or layout panels over the holder they reach."""

from collections.abc import Callable, Iterable, Iterator, Mapping
from dataclasses import dataclass
from functools import partial
from itertools import chain
from types import MappingProxyType
from typing import Final, Protocol, runtime_checkable

import bpy
from expression import NOTHING, Ok, Option, Some
from expression.collections import seq
import msgspec
import rna_prop_ui

from rasm.addons.commands.placements import PopupKind, PopupTarget
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import acquired_rows, Acquisitions, Declaration
from rasm.addons.settings.attachments import Attached
from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.conditions import Condition, satisfied
from rasm.datablocks.rna.paths import context_path, is_collection, rna_definition, root_in, Struct, struct_at
from rasm.datablocks.rna.properties import annotated
from rasm.datablocks.snapshots.storage import Host
from rasm.editors.layout.buttons import Opens, OperatorButton
from rasm.editors.layout.controls import draw_panel, Property
from rasm.editors.layout.lists.items import ItemList
from rasm.editors.layout.members import At, Member, owner_key, ResolvedMember
from rasm.editors.layout.presets import StoreCommand
from rasm.editors.layout.rows import joined_draws, realized, Row, RowContent, RowDraw
from rasm.editors.layout.stores import Replacement, Store
from rasm.records.faults import combined, Outcome
from rasm.records.fields import label

# --- [TYPES] ----------------------------------------------------------------------------

type Holders = Callable[[Struct, bpy.types.Context], tuple[Struct, ...]]
type StoreDraws = tuple[RowDraw, Callable[[RowDraw], RowDraw]]


@runtime_checkable
class Selection(Row, Protocol):
    """A row that supplies the current selection to a section."""

    def picked(self, identity: Identity, /) -> Outcome[Holders]:
        """Resolve the selected items for the current display context."""
        ...


@runtime_checkable
class Container(Protocol):
    """Layout declaration holding rows of its own."""

    @property
    def children(self) -> tuple[RowContent, ...]:
        """Rows the declaration holds."""
        ...


# --- [CONSTANTS] ------------------------------------------------------------------------

DEFAULT_CONTEXT: Final = msgspec.convert(bpy.app.translations.contexts.default, str)

# --- [MODELS] ---------------------------------------------------------------------------


class Items(msgspec.Struct, frozen=True, kw_only=True):
    """Collection whose items each draw the section under their name, open state in the item boolean `expanded` names, else per item in the region."""

    collection: Member
    expanded: Option[str] = NOTHING


class Section(msgspec.Struct, frozen=True, kw_only=True):
    """Rows under a header over the holder `holder` reaches from the drawing holder, drawn as a panel or layout panel."""

    key: Key
    title: Option[str] = NOTHING
    description: str | None = None
    rows: tuple[RowContent, ...] = ()
    header: tuple[RowContent, ...] = ()
    enable: Option[Member] = NOTHING
    store: Option[Store] = NOTHING
    condition: Option[Condition] = NOTHING
    holder: Option[Member | Selection | Items] = NOTHING
    absent: tuple[RowContent, ...] = ()
    opened: bool = False
    split: bool = True
    translation_context: str = DEFAULT_CONTEXT

    @property
    def label(self) -> str:
        """Header text: the stated title, else the acronym-preserving label of the key."""
        return self.title.default_with(lambda: label(self.key))

    @property
    def popover(self) -> Option["Section"]:
        """Values popover section of the store that a panel registers."""
        return self.store.map(
            lambda store: Section(
                key=store.panel,
                title=Some("Values"),
                description="Apply presets, lock fields, copy values, and restore earlier values" if store.presets.is_some() else "Copy values and restore earlier values",
                rows=(store,),
            )
        )

    @property
    def children(self) -> tuple[RowContent, ...]:
        """All declared rows, including the rows derived from a store's form."""
        return (*self._rows, *(row for store in self.store.to_list() for row in field_rows(store.attachment.form, store.attachment.key, store.fields)))

    @property
    def _rows(self) -> tuple[RowContent, ...]:
        return (*self.rows, *self.header, *self.absent, *(held for held in self.holder.to_list() if isinstance(held, Selection)))

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Acquires the attachment needed to build the registered store fields."""
        return tuple(store.attachment for store in self.store.to_list())

    def acquisitions(self, identity: Identity, /) -> Outcome[Acquisitions]:
        """Acquires the attachments its holder, item collection, header boolean, and store host read, then the store and every held row."""
        match self.holder.to_optional():
            case Member() as member:
                held_members: tuple[Member, ...] = (member,)
            case Items(collection=collection):
                held_members = (collection,)
            case _:
                held_members = ()
        members = (*held_members, *self.enable.to_list(), *(member for store in self.store.to_list() for member in store.host.to_list()))
        fields = self.store.map(lambda store: store.attachment.bound(identity).map(lambda attached: field_rows(attached.form, store.attachment.key, store.fields))).default_value(Ok(()))
        return fields.map(lambda rows: (*(declaration for member in members for declaration in member.prerequisites), *acquired_rows((*self.store.to_list(), *self._rows, *rows))))

    def realized(self, identity: Identity) -> "Outcome[SectionDraws]":
        """Binds one set of header, body and holder callbacks for any panel placement."""
        enable = self.enable.map(lambda member: member.realized(identity, bpy.types.BoolProperty).map(Some)).default_value(Ok(NOTHING))
        store = self.store.map(lambda held: stored(held, identity).map(Some)).default_value(Ok(NOTHING))
        return combined(
            partial(self._arrange, identity.identifier(self.key)),
            enable,
            store,
            realized(self.header, identity),
            realized(self.rows, identity),
            realized(self.absent, identity),
            self._holding(identity),
        )

    def _holding(self, identity: Identity) -> Outcome[Holders]:
        match self.holder.to_optional():
            case None:
                return Ok(lambda holder, _context: (holder,))
            case Member() as member:
                return member.realized(identity).map(lambda bound: partial(held_structs, bound))
            case Selection() as listed:
                return listed.picked(identity)
            case Items(collection=collection):
                return collection.realized(identity, bpy.types.CollectionProperty).map(lambda bound: partial(held_structs, bound))

    def _arrange(self, name: str, enable: Option[ResolvedMember[bpy.types.BoolProperty]], store: Option[StoreDraws], header: RowDraw, rows: RowDraw, absent: RowDraw, reach: Holders) -> "SectionDraws":
        contents = store.starmap(lambda _header, body: body(rows)).default_value(rows)
        tools = (header, *(buttons for buttons, _ in store.to_list()))
        has_header = bool(self.header) or store.is_some()
        items = self.holder.to_optional()
        title = self.label

        def enabled_at(holder: Struct, context: bpy.types.Context) -> Option[At]:
            return enable.bind(lambda bound: bound.at(holder, context))

        def available(layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> bool:
            return bool(layout.active) and satisfied(self.condition, context, Some(holder))

        def conditioned(draw: RowDraw, layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
            layout.active = available(layout, holder, context)
            draw(layout, holder, context)

        def draw_body(layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
            layout.use_property_split = layout.use_property_decorate = self.split
            layout.active = available(layout, holder, context) and enabled_at(holder, context).starmap(getattr).default_value(value=True)
            contents(layout, holder, context)

        def draw_enable(layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
            seq.iter(lambda at: layout.prop(at[0], at[1], text=""))(enabled_at(holder, context).to_list())

        def headed(caption: str, layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context, *, translate: bool) -> None:
            draw_enable(layout, holder, context)
            layout.label(text=caption, text_ctxt=self.translation_context, translate=translate)
            if has_header:
                right = layout.row(align=True)
                right.alignment = "RIGHT"
                joined_draws(tools, right.row(align=True), holder, context)

        def panel(layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
            heading = rna_definition(holder).name_property if isinstance(items, Items) else None
            caption = str(getattr(holder, heading.identifier)) if heading is not None else title
            match items:
                case Items(expanded=Some(flag)):
                    layouts = layout.panel_prop(holder, flag)
                case _:
                    key = f"{name}_{owner_key(holder)}" if isinstance(items, Items) else name
                    layouts = layout.panel(key, default_closed=not self.opened)
            draw_panel((partial(conditioned, partial(headed, caption, translate=heading is None)), draw_body), layouts, holder, context)

        def draw_preset(layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
            joined_draws(tools, layout.row(align=True), holder, context)

        shown = partial(draw_holders, reach, panel, absent)
        native = not isinstance(items, Items)
        return SectionDraws(
            shown=shown,
            draw=partial(draw_holders, reach, draw_body, absent) if native else shown,
            draw_header=Some(partial(draw_holders, reach, partial(conditioned, draw_enable), None)) if native and enable.is_some() else NOTHING,
            draw_header_preset=Some(partial(draw_holders, reach, partial(conditioned, draw_preset), None)) if native and has_header else NOTHING,
            present=lambda context: bool(self.absent or reach(context, context)),
        )

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Realizes the section as one layout panel per holder."""
        return self.realized(identity).map(lambda draws: draws.shown)


@dataclass(frozen=True, slots=True, kw_only=True)
class SectionDraws:
    """Native panel and layout-panel callbacks over the same members."""

    shown: RowDraw
    draw: RowDraw
    draw_header: Option[RowDraw]
    draw_header_preset: Option[RowDraw]
    present: Callable[[bpy.types.Context], bool]


# --- [OPERATIONS] -----------------------------------------------------------------------


def draw_holders(reach: Holders, draw: RowDraw, absent: RowDraw | None, layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context, /) -> None:
    """Draws over the reached holders or draws the absence content over the original holder."""
    match reach(holder, context):
        case () if absent is not None:
            absent(layout, holder, context)
        case holders:
            seq.iter(lambda current: draw(layout, current, context))(holders)


def stored(store: Store, identity: Identity) -> Outcome[StoreDraws]:
    """Mounts the store controls and its fields over one live host lookup."""
    owner = store.attachment.owner
    host = store.host.map(lambda member: member.realized(identity).map(Some)).default_value(Ok(NOTHING))
    buttons = (Opens(target=PopupTarget(store.panel, PopupKind.PANEL), keywords={"text": ""}, icon=Some("PRESET")), OperatorButton(target=store.commands[StoreCommand.RESET], keywords={"text": ""}))

    def bound(found: Option[ResolvedMember]) -> Outcome[StoreDraws]:
        return store.attachment.bound(identity).bind(
            lambda attached: combined(
                lambda buttons, fields: (partial(placed, attached, found, buttons, None), lambda rows: partial(placed, attached, found, fields, rows)),
                realized(buttons, identity),
                realized(field_rows(attached.form, store.attachment.key, store.fields), identity),
            )
        )

    def placed(
        attached: Attached[bpy.types.PropertyGroup], found: Option[ResolvedMember], draw: RowDraw, rows: RowDraw | None, layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context
    ) -> None:
        host: Option[Host] = found.map(lambda held: held.at(holder, context).bind(lambda at: Some(value) if isinstance(value := getattr(*at), owner) else NOTHING)).default_with(
            lambda: Some(holder) if isinstance(holder, owner) else root_in(owner, context)
        )

        if isinstance(host, Some):
            layout.context_pointer_set(attached.name, host.value)
        if rows is not None:
            rows(layout, holder, context)
        if isinstance(host, Some):
            match rows:
                case None:
                    layout.emboss = "NONE"
                    draw(layout, holder, context)
                case _:
                    draw(layout, attached.struct(host.value), context)

    return host.bind(bound)


# --- [WALKS]


def sections_in(rows: Iterable[object]) -> Iterator[Section]:
    """Yields each section before its descendants."""
    return (found for row in rows for found in chain((row,) if isinstance(row, Section) else (), sections_in(row.children) if isinstance(row, Container) else ()))


# --- [FIELDS]


def field_rows(struct: type[Struct], key: Key, replacements: Mapping[str, Replacement] = MappingProxyType({})) -> tuple[RowContent, ...]:
    """Rows over the properties a struct class declares, hidden ones left out, and the custom properties block of `ID` structs."""

    def field(name: str, deferred: bpy.props._PropertyDeferred) -> tuple[RowContent, ...]:
        member, nested, target = Member(root=struct, path=(name,)), f"{key}_{name}", deferred.keywords.get("type")
        title = str(deferred.keywords.get("name", name))
        translation = str(deferred.keywords.get("translation_context", DEFAULT_CONTEXT))
        match deferred.function:
            case _ if name in replacements:
                return (replacements[name](member),)
            case bpy.props.PointerProperty if isinstance(target, type) and issubclass(target, bpy.types.PropertyGroup):
                return (Section(key=nested, title=Some(title), translation_context=translation, holder=Some(member), rows=field_rows(target, nested, replacements)),)
            case bpy.props.CollectionProperty if isinstance(target, type) and issubclass(target, bpy.types.PropertyGroup):
                listed = ItemList(key=nested, collection=member)
                return (listed, Section(key=f"{nested}_item", title=Some(title), translation_context=translation, holder=Some(listed), rows=field_rows(target, f"{nested}_item", replacements)))
            case _:
                return (Property(target=member),)

    declared = tuple(row for name, deferred in annotated(struct).items() if "HIDDEN" not in deferred.keywords.get("options", ()) for row in field(name, deferred))
    custom = issubclass(struct, bpy.types.ID) and not issubclass(struct, (bpy.types.PropertyGroup, bpy.types.AddonPreferences))
    return (*declared, *((Section(key=f"{key}_custom_properties", title=Some(rna_prop_ui.PropertyPanel.bl_label), rows=(partial(customized, struct),)),) if custom else ()))


def customized(struct: type[Struct], layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
    """Draws the holder's custom properties through the host's property block, over the context path that reaches it."""
    seq.iter(lambda member: rna_prop_ui.draw(layout, context, member, struct))(context_path(holder).to_list())


# --- [HOLDERS]


def held_structs[P: bpy.types.Property](bound: ResolvedMember[P], holder: Struct, context: bpy.types.Context) -> tuple[Struct, ...]:
    """Struct the bound pointer reaches from the holder, or each item of the bound collection."""
    found = bound.at(holder, context).bind(lambda at: struct_at(at[0], at[1:])).to_optional()
    return tuple(found) if is_collection(found) else () if found is None else (found,)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Items", "Section", "SectionDraws", "Selection", "field_rows", "sections_in"]
