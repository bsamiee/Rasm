"""Collection lists drawn through Blender 5.4 `UIList` with native region-owned active index when no active property is bound."""

import builtins
from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from functools import partial
from hashlib import blake2s
from types import MappingProxyType
from typing import Generic, TypeVar

from bl_ui import UI_MT_list_item_context_menu
from bl_ui.generic_ui_list import draw_ui_list
import bpy
from expression import Error, NOTHING, Nothing, Ok, Option, option, Some, try_downcast
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, combined, Fault, joined, Outcome, paired, Reason

from ...commands.modal import Gesture, Modal, Travel
from ...commands.native import Operation
from ...commands.operators import Answer, Call, Done, Empty, Operator
from ...commands.placements import Placement
from ...data.lifecycle.acquisitions import Classes, Tier
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import acquired_rows, Acquisitions, Declaration
from ...data.rna.conditions import Condition
from ...data.rna.descriptors import assign
from ...data.rna.paths import context_path, Native, rna, Struct, struct_at
from ...data.rna.properties import annotated, Callbacks, pointed, replaced_keywords
from ...errors import HostReason
from ...settings.attachments import Attached, Attachment
from ..resources.theme import Metrics
from .members import At, Member, owner_key, ResolvedMember
from .rows import ConditionalRow, draw_button, FUNCTIONS, Keywords, operator_button, Property, realized, RowContent, RowDraw

# --- [TYPES] ----------------------------------------------------------------------------

type Predicate[O: Struct] = Condition | Callable[[bpy.types.Context, bpy.types.UIList, O], Outcome[bool]]
type MoveTarget = tuple[bpy.types.bpy_prop_collection_idprop[Struct], int, int]
T_co = TypeVar("T_co", bound=bpy.types.PropertyGroup, covariant=True, default=bpy.types.PropertyGroup)
O_contra = TypeVar("O_contra", bound=Struct, contravariant=True, default=Struct)

# --- [MODELS] ---------------------------------------------------------------------------


class RegionSelection(msgspec.Struct, frozen=True, kw_only=True):
    """Blender 5.4 region-owned active item index reference (`Region.active_item_index_get/set`)."""

    region: bpy.types.Region
    listtype_name: str
    list_id: str


class Drag(msgspec.Struct, frozen=True, kw_only=True):
    """Visible storage slots and native selection captured when a drag starts."""

    start: int
    pitch: float
    rows: tuple[int, ...]
    size: int
    items: At
    selection: At | RegionSelection


class ItemList(ConditionalRow, Generic[T_co, O_contra], frozen=True, kw_only=True):  # ruff: ignore[non-pep695-generic-class]
    """`UIList` over a host collection using native Blender 5.4 region-owned selection (`None`, `""`) when `active` is omitted."""

    # --- [STATE]

    key: Key
    collection: Member
    active: Option[Member] = NOTHING
    attachment: Option[Attachment[T_co]] = NOTHING
    cells: tuple[RowContent, ...] = ()
    side: tuple[RowContent, ...] = ()
    absent: tuple[RowContent, ...] = ()
    menu: tuple[RowContent, ...] = ()
    tip: Option[str] = NOTHING
    order: Option[str] = NOTHING
    icon: Option[str] = NOTHING
    where: Option[Predicate[O_contra]] = NOTHING
    enabled: Option[Predicate[O_contra]] = NOTHING
    move: Option[Callable[[bpy.types.Context, int, int], Outcome[None]]] = NOTHING
    filters: Option[builtins.type[bpy.types.PropertyGroup]] = NOTHING
    keywords: Keywords = MappingProxyType({})

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Attachments the collection and `active` members read."""
        return tuple(held for member in (self.collection, *self.active.to_list()) for held in member.prerequisites)

    @property
    def children(self) -> tuple[RowContent, ...]:
        """Cell, side, absent, and menu rows."""
        return (*self.cells, *self.side, *self.absent, *self.menu)

    @property
    def _drag_key(self) -> Key:
        """Key of the drag operator."""
        return f"{self.key}_drag"

    # --- [SELECTION]

    def picked(self, identity: Identity) -> Outcome[Callable[[Struct, bpy.types.Context], tuple[Struct, ...]]]:
        """Reads the active item at the drawing holder using bound `active` or Blender 5.4 `Region.active_item_index_get`."""
        name = identity.name(bpy.types.UIList, self.key)

        def pick(collection: ResolvedMember[bpy.types.CollectionProperty], active: Option[ResolvedMember[bpy.types.IntProperty]], holder: Struct, context: bpy.types.Context) -> tuple[Struct, ...]:
            def selected(owner: Native, member: str) -> tuple[Struct, ...]:
                index = active.map(lambda bound: bound.at(holder, context).starmap(getattr).default_value(-1)).default_with(
                    lambda: option.of_optional(context.region).map(lambda region: region.active_item_index_get(name, list_instance(owner, member))).default_value(-1)
                )
                return tuple(struct_at(owner, (member, index), bpy.types.bpy_struct).to_list()) if 0 <= index < len(getattr(owner, member)) else ()

            return collection.at(holder, context).starmap(selected).default_value(())

        return self._selection(identity).map(lambda parts: partial(pick, *parts))

    # --- [DRAWING]

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Realizes the list with its entry buttons and side column, absent rows while no owner holds the collection."""

        def built(parts: tuple[ResolvedMember[bpy.types.CollectionProperty], Option[ResolvedMember[bpy.types.IntProperty]]]) -> Outcome[RowDraw]:
            collection, selection = parts
            tip = item_property(self.tip, collection.descriptor.prop.fixed_type, bpy.types.StringProperty)
            keywords = {**self.keywords, **({"sort_lock": True} if supports_dragging(self.move, collection) else {})}
            tipped = tip.map(lambda held: {**keywords, **held.map(lambda prop: {"item_dyntip_propname": prop.identifier}).default_value({})})
            return combined(
                lambda options, side, absent: partial(self.shown, identity, collection, selection, identity.name(bpy.types.UIList, self.key), options, side, absent),
                tipped,
                realized(self.side, identity),
                realized(self.absent, identity),
            )

        return self._selection(identity).bind(built)

    def shown(
        self,
        identity: Identity,
        collection: ResolvedMember[bpy.types.CollectionProperty],
        selection: Option[ResolvedMember[bpy.types.IntProperty]],
        name: str,
        keywords: Keywords,
        side: RowDraw,
        absent: RowDraw,
        layout: bpy.types.UILayout,
        holder: Struct,
        context: bpy.types.Context,
    ) -> None:
        """Draws the list using native 5.4 region-owned selection (`None`, `""`) when `selection` is Nothing, or bound RNA `active` otherwise."""

        def column(listing: At, active: tuple[Native | None, str]) -> bpy.types.UILayout:
            list_id = list_instance(*listing)
            paths = (
                tuple(path for owner, member in (listing, active) if owner is not None for path in context_path(owner, member).to_list())
                if collection.descriptor.prop.is_runtime and self.move.is_none()
                else ()
            )
            match paths:
                case (items, index) if "rows" not in keywords:
                    stock: bpy.types.UILayout = draw_ui_list(layout, context, name, unique_id=list_id, list_path=items, active_index_path=index, **keywords)  # ty: ignore[invalid-argument-type]
                    return stock
                case _:
                    row = layout.row()
                    options = {key: value for key, value in keywords.items() if key not in {"insertion_operators", "move_operators", "menu_class_name"}}
                    getattr(row, FUNCTIONS["template_list"].identifier)(name, list_id, *listing, *active, **options)
                    buttons = row.column(align=True)
                    match paths:
                        case (items, index):
                            entry_buttons(identity, buttons, items, index, keywords, occupied=bool(getattr(*listing)))
                        case _:
                            pass
                    return buttons

        match collection.at(holder, context), selection.map(lambda bound: bound.at(holder, context)):
            case Nothing(), _:
                absent(layout, holder, context)
            case Some(listing), Nothing():
                side(column(listing, (None, "")), holder, context)
            case Some(listing), Some(Some(picking)):
                side(column(listing, picking), holder, context)
            case _:
                pass

    # --- [RESOLUTION]

    def _resolved(self, identity: Identity) -> Outcome[tuple[ResolvedMember[bpy.types.CollectionProperty], Option[ResolvedMember], Option[Member[type[Struct]]]]]:
        """Resolves the collection, optional `active` property, and optional index member (Nothing when using native 5.4 region-owned active index)."""

        def resolved(
            listing: Member[type[Struct]], pointing: Option[Member[type[Struct]]]
        ) -> Outcome[tuple[ResolvedMember[bpy.types.CollectionProperty], Option[ResolvedMember], Option[Member[type[Struct]]]]]:
            shared = issubclass(listing.root, bpy.types.ID) and pointing.map(lambda member: (member.root, member.reach) == (listing.root, listing.reach)).default_value(value=True)
            active: Outcome[Option[ResolvedMember]] = pointing.map(lambda member: member.resolved().map(Some)).default_value(Ok(NOTHING))

            def selection_for(bound_active: Option[ResolvedMember]) -> Option[Member[type[Struct]]]:
                match bound_active:
                    case Nothing():
                        return NOTHING
                    case Some(held) if isinstance(held.descriptor.prop, bpy.types.IntProperty):
                        return pointing
                    case Some():
                        return Some(Member[type[Struct]](root=listing.root if shared else bpy.types.WindowManager, path=(identity.identifier(self.key),), reach=listing.reach if shared else NOTHING))

            return combined(lambda collection, bound_active: (collection, bound_active, selection_for(bound_active)), listing.resolved(bpy.types.CollectionProperty), active)

        pointing: Outcome[Option[Member[type[Struct]]]] = self.active.map(lambda member: member.located(identity).map(Some)).default_value(Ok(NOTHING))
        return joined(resolved, self.collection.located(identity), pointing)

    def _selection(self, identity: Identity, /) -> Outcome[tuple[ResolvedMember[bpy.types.CollectionProperty], Option[ResolvedMember[bpy.types.IntProperty]]]]:
        """Binds the selected index after the attachment tier has opened."""
        return self._resolved(identity).bind(
            lambda parts: parts[2].map(lambda selected: selected.resolved(bpy.types.IntProperty).map(lambda bound: (parts[0], Some(bound)))).default_value(Ok((parts[0], NOTHING)))
        )

    # --- [REGISTRATION]

    def acquisitions(self, identity: Identity, /) -> Outcome[Acquisitions]:
        """Acquires attachment, drag operator, list class, and row context menu without registering hidden `IntProperty` shims when `active` is omitted."""

        def drag_item(_call: Call[Empty]) -> Outcome[Answer]:
            """Drags the active item by list rows, Escape restoring its row."""
            return Ok(Done())

        def built(name: str, collection: ResolvedMember[bpy.types.CollectionProperty], active: Option[ResolvedMember], selection: Option[Member[type[Struct]]]) -> Acquisitions:
            pointer = active.filter(lambda bound: not isinstance(bound.descriptor.prop, bpy.types.IntProperty))
            bridge = pointer.bind(
                lambda bound: selection.map(
                    lambda target: (
                        target,
                        replaced_keywords(
                            bpy.props.IntProperty(options={"HIDDEN", "SKIP_SAVE"}), Callbacks(get=partial(selected_index, collection, bound), set=partial(write_selected, collection, bound))
                        ),
                    )
                )
            )
            dragging = supports_dragging(self.move, collection)
            active_prop = selection.map(lambda target: str(target.path[-1]))
            begin = partial(drag_began, self.where, name, collection.descriptor.prop, active_prop)
            modal = Modal(gesture=Gesture.DRAG_Y, begin=begin, preview=partial(drag_previewed, self.move), restore=partial(drag_restored, self.move))
            return (
                *self.attachment.to_list(),
                *acquired_rows(self.children),
                *((Tier.ATTACHMENTS, pointed(target.root, rna(target.path), prop)) for target, prop in bridge.to_list()),
                *((Operator[Empty](form=Empty, run=drag_item, invoke=Some(modal), options=frozenset({"INTERNAL", "UNDO"}), named=Some(self._drag_key)),) if dragging else ()),
                (Tier.INTERFACE, Classes(build=partial(self._classes, identity, name, collection, dragging=dragging))),
                *(((Tier.APPENDS, self._menu(identity, name)),) if self.menu else ()),
            )

        return self._resolved(identity).map(lambda parts: built(identity.name(bpy.types.UIList, self.key), *parts))

    def _classes(self, identity: Identity, name: str, collection: ResolvedMember[bpy.types.CollectionProperty], *, dragging: bool) -> Outcome[tuple[builtins.type[bpy.types.UIList], ...]]:
        """Builds the list class once its tier opens and its fields, cells, item members, and drag operator resolve."""
        fixed = collection.descriptor.prop.fixed_type
        label = item_name(collection.descriptor.prop)

        def fielded(attachment: Attachment[T_co]) -> Outcome[tuple[RowDraw, ...]]:
            return attachment.bound(identity).bind(
                lambda attached: accumulated(
                    realized((Property(target=Member(root=attached.form, path=(member,)), keywords={"text": ""}),), identity).map(lambda draw: partial(draw_grouped, attached, draw))
                    for member in annotated(attached.form)
                )
            )

        cells = paired(self.attachment.map(fielded).default_value(Ok(())), realized(self.cells, identity))
        icon = item_property(self.icon, fixed, bpy.types.IntProperty)
        drag = Some(identity.name(bpy.types.Operator, self._drag_key)) if dragging else NOTHING

        def classed(parts: tuple[tuple[tuple[RowDraw, ...], RowDraw], Option[bpy.types.IntProperty], Option[bpy.types.Property]]) -> builtins.type[bpy.types.UIList]:
            (fields, drawn), icons, order = parts
            shown = (*fields, drawn)

            def draw_item(
                ui: bpy.types.UIList,
                context: bpy.types.Context,
                layout: bpy.types.UILayout,
                data: Struct,
                item: O_contra,
                icon: int,
                active_data: Struct | None,
                active_property: str,
                index: int = 0,
                _flt_flag: int = 0,
            ) -> None:
                editable = self.enabled.map(lambda predicate: eval_predicate(predicate, context, ui, item)).default_value(Ok(True))

                def is_active_row() -> bool:
                    match active_data, active_property, context.region:
                        case bpy.types.bpy_struct() as owner, str(prop), _ if prop:
                            return read_selection((owner, prop)) == index
                        case _, _, bpy.types.Region() as region:
                            return region.active_item_index_get(name, ui.list_id) == index
                        case _:
                            return False

                def drawn_item(*, enabled: bool) -> None:
                    row = layout.row(align=True)
                    row.enabled = enabled
                    value = icons.map(lambda prop: getattr(item, prop.identifier)).default_value(icon)
                    label.map(lambda named: row.prop(item, named, text="", emboss=False, icon_value=value)).default_with(lambda: row.label(text="", icon_value=value))

                    def handle(grip: str) -> None:
                        row.context_pointer_set(name, data)
                        seq.iter(lambda owner: row.context_pointer_set(active_key(name), owner))(option.of_optional(active_data).to_list())
                        identity.telemetry.faulted(draw_button(row, FUNCTIONS["operator"], (grip, ()), {"text": "", "icon": "GRIP", "emboss": False}, invoked=True))

                    match ui.layout_type:
                        case "DEFAULT":
                            seq.iter(lambda cell: cell(row, item, context))(shown)
                            seq.iter(handle)(drag.filter(lambda _: is_active_row()).to_list())
                        case "COMPACT":
                            pass

                seq.iter(lambda enabled: drawn_item(enabled=enabled))(identity.telemetry.settled(editable).to_list())

            def filter_items(ui: bpy.types.UIList, context: bpy.types.Context, data: Struct, propname: str) -> tuple[list[int], list[int]]:
                items: bpy.types.bpy_prop_collection[O_contra] = getattr(data, propname)
                flag, held, where = ui.bitflag_filter_item, identity.telemetry.reported(eval_predicate), self.where.to_optional()
                named = name_flags(ui, label, items)
                match where:
                    case None:
                        flags = named
                    case _:
                        accepted = named or [flag] * len(items)
                        hidden = ui.bitflag_item_never_show
                        flags = [kept if kept and held(where, context, ui, item) == Some(True) else hidden for kept, item in zip(accepted, items, strict=True)]
                match order, label:
                    case _ if ui.use_filter_sort_lock:
                        return flags, []
                    case _, Some(member) if ui.use_filter_sort_alpha:
                        return flags, bpy.types.UI_UL_list.sort_items_by_name(items, member)  # ty: ignore[invalid-explicit-return]
                    case Some(bound), _:
                        ranked = partial(ranked_item, bound)
                        return flags, bpy.types.UI_UL_list.sort_items_helper([(position, *ranked(item)) for position, item in enumerate(items)], lambda row: row[1:])  # ty: ignore[invalid-explicit-return]
                    case _:
                        return flags, []

            def draw_filter(ui: bpy.types.UIList, _context: bpy.types.Context, layout: bpy.types.UILayout) -> None:
                line = layout.row()
                names = line.row(align=True)
                names.prop(ui, "filter_name", text="", icon="VIEWZOOM", placeholder="Search")
                names.prop(ui, "use_filter_invert", toggle=True, icon_only=True, icon="ARROW_LEFTRIGHT")

                def sorted_by(sorts: bpy.types.UILayout) -> None:
                    sorts.prop(ui, "use_filter_sort_alpha", toggle=True, icon_only=True)
                    sorts.prop(ui, "use_filter_sort_reverse", toggle=True, icon_only=True, icon="SORT_DESC" if ui.use_filter_sort_reverse else "SORT_ASC")

                seq.iter(sorted_by)(option.of_optional(None if ui.use_filter_sort_lock else line.row(align=True)).to_list())
                seq.iter(lambda form: seq.iter(lambda member: layout.prop(ui, member))(annotated(form)))(self.filters.to_list())

            filtering = {"filter_items": filter_items} if self.where.is_some() or order.is_some() else {}
            declared = self.filters.map(lambda form: {"__annotations__": annotated(form), "draw_filter": draw_filter}).default_value({})
            return type(name, (bpy.types.UIList,), {"bl_idname": name, "draw_item": draw_item, **filtering, **declared})

        return paired(cells, icon, item_property(self.order, fixed, bpy.types.Property)).map(lambda parts: (classed(parts),))

    @contextmanager
    def _menu(self, identity: Identity, name: str) -> Generator[Outcome[None]]:
        """Appends the menu rows to the list row context menu without private `_bpy_types` imports."""
        with ExitStack() as stack:

            def added(draw: RowDraw) -> None:
                shown = partial(draw_list_menu, name, draw)
                UI_MT_list_item_context_menu.append(shown)  # ty: ignore[invalid-argument-type]
                stack.callback(UI_MT_list_item_context_menu.remove, shown)  # ty: ignore[invalid-argument-type]

            yield realized(self.menu, identity).map(added)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [DRAWING]


def entry_buttons(identity: Identity, column: bpy.types.UILayout, items: str, index: str, keywords: Keywords, /, *, occupied: bool) -> None:
    """Draws stock add, remove, menu, and move buttons beside a bound list."""
    values = {"list_path": items, "active_index_path": index}

    def button(layout: bpy.types.UILayout, operation: Operation, icon: str, **properties: str) -> None:
        identity.telemetry.faulted(operator_button(layout, identity, Placement(operation, values | properties), {"text": "", "icon": icon}))

    def insertion() -> None:
        button(column, bpy.ops.uilist.entry_add, "ADD")
        removal = column.column(align=True)
        removal.enabled = occupied
        button(removal, bpy.ops.uilist.entry_remove, "REMOVE")
        column.separator()

    def menu(name: str) -> None:
        column.menu(name, text="", icon="DOWNARROW_HLT")
        column.separator()

    seq.iter(lambda draw: draw())((
        *((insertion,) if keywords.get("insertion_operators", True) else ()),
        *(partial(menu, name) for name in (keywords.get("menu_class_name"),) if isinstance(name, str) and name),
        *(
            partial(button, column, bpy.ops.uilist.entry_move, icon, direction=direction)
            for direction, icon in (("UP", "TRIA_UP"), ("DOWN", "TRIA_DOWN"))
            if occupied and keywords.get("move_operators", True)
        ),
    ))


# --- [RESOLUTION]


def item_name(collection: bpy.types.CollectionProperty, /) -> Option[str]:
    return option.of_optional(collection.fixed_type).bind(lambda schema: option.of_optional(schema.name_property)).map(lambda prop: prop.identifier)


def item_property[P: bpy.types.Property](found: Option[str], fixed: bpy.types.Struct | None, kind: type[P]) -> Outcome[Option[P]]:
    """Resolves a field against the collection's native item schema."""
    return found.map(
        lambda name: (
            option
            .of_optional(fixed)
            .bind(lambda schema: option.of_optional(try_downcast(kind, schema.properties.get(name))))
            .to_result_with(lambda: Fault.of(Reason.ABSENT, fixed, member=name))
            .map(Some)
        )
    ).default_value(Ok(NOTHING))


def supports_dragging(move: Option[Callable[[bpy.types.Context, int, int], Outcome[None]]], collection: ResolvedMember[bpy.types.CollectionProperty]) -> bool:
    """Whether the list reorders by drag: a stated move or a `bpy.props` collection."""
    return move.is_some() or collection.descriptor.prop.is_runtime


# --- [SELECTION]


def list_instance(owner: Native, member: str, /) -> str:
    """Returns a compact ID for a collection binding within a registered list type."""
    return blake2s(repr((owner_key(owner), member)).encode(), digest_size=16).hexdigest()


def name_flags[O: Struct](ui: bpy.types.UIList, label: Option[str], items: "bpy.types.bpy_prop_collection[O]") -> list[int]:
    """Uses the host's name filter and a single mask for the optional inversion."""
    return label.map(lambda member: bpy.types.UI_UL_list.filter_items_by_name(ui.filter_name, ui.bitflag_filter_item, items, member, reverse=ui.use_filter_invert)).default_value([]) or []


def selected_index(collection: ResolvedMember[bpy.types.CollectionProperty], active: ResolvedMember, owner: Struct) -> int:
    """Index of the item the active pointer holds, -1 for none."""
    items = collection.at(owner, bpy.context).starmap(getattr)
    pointer = active.at(owner, bpy.context).starmap(getattr)
    return next((index for members in items.to_list() for held in pointer.to_list() for index, item in enumerate(members) if item == held), -1)


def write_selected(collection: ResolvedMember[bpy.types.CollectionProperty], active: ResolvedMember, owner: Struct, index: int) -> None:
    """Points the active pointer at the item at index, clearing it for a negative index."""
    seq.iter(lambda write: write())(
        partial(setattr, holder, key, members[index] if index >= 0 else None)
        for members in collection.at(owner, bpy.context).starmap(getattr).to_list()
        if index < len(members)
        for holder, key in active.at(owner, bpy.context).to_list()
    )


def read_selection(selection: At | RegionSelection) -> int:
    """Reads the current active item index from either a bound RNA property or a Blender 5.4 region."""
    match selection:
        case RegionSelection(region=region, listtype_name=listtype_name, list_id=list_id):
            return region.active_item_index_get(listtype_name, list_id)
        case (owner, member):
            return int(getattr(owner, member))


def update_selection(selection: At | RegionSelection, row: int) -> Outcome[None]:
    """Updates the active item index on either a bound RNA property or a Blender 5.4 region."""
    match selection:
        case RegionSelection(region=region, listtype_name=listtype_name, list_id=list_id):
            try:
                region.active_item_index_set(listtype_name, list_id, row)
            except (RuntimeError, ReferenceError, TypeError) as error:
                return Error(Fault.of(HostReason.REFUSED, "Region.active_item_index_set", error))
            return Ok(None)
        case (owner, member):
            return assign(owner, member, row).map_error(partial(Fault.of, HostReason.REFUSED, member)).map(lambda _: None)


# --- [CLASS]


def eval_predicate[O: Struct](predicate: Predicate[O], context: bpy.types.Context, ui: bpy.types.UIList, item: O) -> Outcome[bool]:
    """Answers a predicate over one item."""
    match predicate:
        case Condition():
            return Ok(predicate.holds(context, Some(item)))
        case _:
            return predicate(context, ui, item)


def ranked_item(prop: bpy.types.Property, item: Struct) -> tuple[bool, object]:
    """Sort key of an item's member value, absent values last and enum identifiers at their item position."""
    value = option.of_optional(getattr(item, prop.identifier, None))
    position = value.map(lambda held: prop.enum_items.find(held) if isinstance(prop, bpy.types.EnumProperty) and isinstance(held, str) else held)
    return position.is_none(), position.default_value(0)


def draw_list_menu(name: str, draw: RowDraw, menu: bpy.types.Menu, context: bpy.types.Context) -> None:
    """Draws the menu rows while the clicked list is the named list."""
    seq.iter(lambda layout: draw(layout, context, context))(
        option.of_optional(menu.layout).filter(lambda _: option.of_optional(context.ui_list).filter(lambda ui: ui.bl_idname == name).is_some()).to_list()
    )


def draw_grouped[T: bpy.types.PropertyGroup](attached: Attached[T], draw: RowDraw, layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
    """Draws over the item's attached group."""
    draw(layout, getattr(holder, attached.name), context)


# --- [DRAGS]


def active_key(name: str, /) -> str:
    """Context member the grip row publishes the selection owner under."""
    return f"{name}_active"


def drag_began[O: Struct](where: Option[Predicate[O]], name: str, collection: bpy.types.CollectionProperty, active_prop: Option[str], context: bpy.types.Context, _travel: Travel) -> Outcome[Drag]:
    """Reads drag state from published owners or Blender 5.4 region-owned active index."""

    def pointer(member: str) -> Outcome[Struct]:
        found: Option[Struct] = option.of_optional(try_downcast(bpy.types.bpy_struct, getattr(context, member, None)))
        return found.to_result_with(partial(Fault.of, Reason.ABSENT, "bpy.context", member=member))

    def resolve_selection(ui: bpy.types.UIList) -> Outcome[At | RegionSelection]:
        match active_prop:
            case Some(index_name):
                return pointer(active_key(name)).map(lambda chosen: (chosen, index_name))
            case Nothing():
                return (
                    option
                    .of_optional(context.region)
                    .map(lambda region: RegionSelection(region=region, listtype_name=name, list_id=ui.list_id))
                    .to_result_with(lambda: Fault.of(Reason.ABSENT, "bpy.context", member="region"))
                )

    def state(ui: bpy.types.UIList, data: Struct) -> Outcome[Drag]:
        items = collection.identifier
        members: bpy.types.bpy_prop_collection[O] = getattr(data, items)
        named = name_flags(ui, item_name(collection), members) or [ui.bitflag_filter_item] * len(members)
        shown = ((index, item) for index, (flag, item) in enumerate(zip(named, members, strict=True)) if flag)
        visible = accumulated(where.map(lambda predicate: eval_predicate(predicate, context, ui, item)).default_value(Ok(True)).map(lambda keep: (index, keep)) for index, item in shown)

        def built(selection: At | RegionSelection) -> Outcome[Drag]:
            pitch = float(Metrics.read().unit) * (1.0 if ui.use_filter_sort_reverse else -1.0)
            origin = read_selection(selection)
            return (
                visible
                .map(lambda flags: tuple(index for index, keep in flags if keep))
                .filter_with(lambda rows: origin in rows, lambda _: Fault.of(Reason.ABSENT, items, member=f"index {origin}"))
                .map(lambda rows: Drag(start=rows.index(origin), pitch=pitch, rows=rows, size=len(members), items=(data, items), selection=selection))
            )

        return resolve_selection(ui).bind(built)

    return joined(state, option.of_optional(context.ui_list).to_result_with(partial(Fault.of, Reason.ABSENT, "bpy.context", member="ui_list")), pointer(name))


def drag_previewed(move: Option[Callable[[bpy.types.Context, int, int], Outcome[None]]], context: bpy.types.Context, state: Drag, travel: Travel) -> Outcome[Option[str]]:
    """Places the dragged item at the row the travel reaches."""
    row = min(max(state.start + round(travel.dy / state.pitch), 0), len(state.rows) - 1)
    return drag_placed(move, context, state, state.rows[row]).map(lambda _: NOTHING)


def drag_restored(move: Option[Callable[[bpy.types.Context, int, int], Outcome[None]]], context: bpy.types.Context, state: Drag) -> Outcome[None]:
    """Returns the dragged item to its row at press."""
    return drag_placed(move, context, state, state.rows[state.start])


def drag_placed(move: Option[Callable[[bpy.types.Context, int, int], Outcome[None]]], context: bpy.types.Context, state: Drag, target: int) -> Outcome[None]:
    """Moves the selected item to the clamped target row and updates the bound or region-owned selection."""

    @catch(exception=ReferenceError)
    def targeted() -> MoveTarget:
        members, selected = getattr(*state.items), read_selection(state.selection)
        current = selected if len(members) == state.size and 0 <= selected < state.size else -1
        return members, current, target

    def reordered(placement: MoveTarget) -> Outcome[None]:
        members, current, row = placement

        def native_move() -> Outcome[None]:
            try:
                members.move(current, row)
            except (TypeError, IndexError) as error:
                return Error(Fault.of(HostReason.REFUSED, "bpy_prop_collection.move", error))
            return Ok(None)

        match current:
            case -1:
                return Error(Fault.of(Reason.ABSENT, state.items[0], member=state.items[1]))
            case _ if row != current:
                return move.map(lambda reorder: reorder(context, current, row)).default_with(native_move).bind(lambda _: update_selection(state.selection, row))
            case _:
                return Ok(None)

    return targeted().map_error(partial(Fault.of, HostReason.REFUSED, state.items[1])).bind(reordered)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ItemList"]
