"""Collection lists drawn through Blender 5.4 `UIList` with native region-owned active index when no active property is bound."""

import builtins
from collections.abc import Callable, Generator
from contextlib import contextmanager
from dataclasses import dataclass
from functools import partial
from hashlib import blake2s
from types import MappingProxyType
from typing import Generic, TypeVar

from bl_ui import UI_MT_list_item_context_menu
import bpy
from expression import Error, NOTHING, Nothing, Ok, Option, option, Some, try_downcast
from expression.collections import seq

from rasm.records.faults import accumulated, combined, Fault, joined, Outcome, paired, Reason

from ...commands.modal import Gesture, Modal, Travel
from ...commands.native import Operation
from ...commands.operators import Answer, Call, Done, Empty, Operator
from ...commands.placements import Placement
from ...data.lifecycle.acquisitions import Classes, hook_draw, Tier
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
type Move = Callable[[bpy.types.Context, int, int], Outcome[None]]
type Index = At | tuple[bpy.types.Region, str, str]
T_co = TypeVar("T_co", bound=bpy.types.PropertyGroup, covariant=True, default=bpy.types.PropertyGroup)
O_contra = TypeVar("O_contra", bound=Struct, contravariant=True, default=Struct)

# --- [MODELS] ---------------------------------------------------------------------------


@dataclass(slots=True, kw_only=True)
class Drag:
    """Native list, visible slots and current item position during one gesture."""

    origin: int
    current: int
    pitch: float
    rows: tuple[int, ...]
    size: int
    items: At
    selection: Index

    def place(self, move: Option[Move], context: bpy.types.Context, target: int) -> Outcome[None]:
        try:
            members = getattr(*self.items)
            match self.current == target, len(members) == self.size:
                case _, False:
                    return Error(Fault.of(Reason.ABSENT, self.items[0], member=self.items[1]))
                case True, _:
                    return Ok(None)
                case _:
                    edit = move.map(lambda reorder: reorder(context, self.current, target)).default_with(lambda: Ok(members.move(self.current, target)))
                    return edit.bind(lambda _: self.selected(target))
        except (ReferenceError, TypeError, IndexError, RuntimeError) as error:
            return Error(Fault.of(HostReason.REFUSED, self.items[0], error, member=self.items[1]))

    def selected(self, target: int) -> Outcome[None]:
        self.current = target
        return write_index(self.selection, target)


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
    move: Option[Move] = NOTHING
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
                size = len(getattr(owner, member))
                match active:
                    case Some(bound):
                        slot = bound.at(holder, context).map(read_index).default_value(-1)
                    case _:
                        slot = region_index(context, name, list_instance(owner, member)).map(lambda held: min(max(read_index(held), 0), size - 1)).default_value(-1)
                return tuple(struct_at(owner, (member, slot), bpy.types.bpy_struct).to_list()) if 0 <= slot < size else ()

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
            occupied = bool(getattr(*listing))
            options = {key: value for key, value in keywords.items() if key in FUNCTIONS["template_list"].parameters}
            if paths:
                options.setdefault("rows", 4 if occupied else 1)
            row = layout.row()
            getattr(row, FUNCTIONS["template_list"].identifier)(name, list_id, *listing, *active, **options)
            buttons = row.column(align=True)
            match paths:
                case (items, index):
                    entry_buttons(identity, buttons, items, index, keywords, occupied=occupied)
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
            modal = Modal(
                gesture=Gesture.DRAG_Y,
                begin=begin,
                preview=lambda context, drag, travel: drag.place(self.move, context, drag.rows[min(max(drag.origin + round(travel.dy / drag.pitch), 0), len(drag.rows) - 1)]).map(lambda _: NOTHING),
                restore=lambda context, drag: drag.place(self.move, context, drag.rows[drag.origin]),
            )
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
                    Property(target=Member(root=attached.form, path=(member,)), keywords={"text": ""}).drawn(identity).map(lambda draw: partial(draw_grouped, attached, draw))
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
                            selected = Some((active_data, active_property)) if active_data is not None else region_index(context, name, ui.list_id)
                            seq.iter(handle)(drag.filter(lambda _: selected.map(read_index).default_value(-1) == index).to_list())
                        case "COMPACT":
                            pass

                seq.iter(lambda enabled: drawn_item(enabled=enabled))(identity.telemetry.settled(editable).to_list())

            def filter_items(ui: bpy.types.UIList, context: bpy.types.Context, data: Struct, propname: str) -> tuple[list[int], list[int]]:
                items: bpy.types.bpy_prop_collection[O_contra] = getattr(data, propname)
                flags = [identity.telemetry.settled(held).default_value(ui.bitflag_item_never_show) for held in filter_flags(self.where, label, context, ui, items)]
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

            filtering = {"filter_items": filter_items} if dragging or self.where.is_some() or order.is_some() else {}
            declared = self.filters.map(lambda form: {"__annotations__": annotated(form), "draw_filter": draw_filter}).default_value({})
            return type(name, (bpy.types.UIList,), {"bl_idname": name, "draw_item": draw_item, **filtering, **declared})

        return paired(cells, icon, item_property(self.order, fixed, bpy.types.Property)).map(lambda parts: (classed(parts),))

    @contextmanager
    def _menu(self, identity: Identity, name: str) -> Generator[Outcome[None]]:
        """Appends the menu rows to the list row context menu without private `_bpy_types` imports."""
        match realized(self.menu, identity):
            case Ok(draw):
                remove = hook_draw(UI_MT_list_item_context_menu, partial(draw_list_menu, name, draw))
                try:
                    yield Ok(None)
                finally:
                    remove()
            case Error(faults):
                yield Error(faults)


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


def supports_dragging(move: Option[Move], collection: ResolvedMember[bpy.types.CollectionProperty]) -> bool:
    """Whether the list reorders by drag: a stated move or a `bpy.props` collection."""
    return move.is_some() or collection.descriptor.prop.is_runtime


# --- [SELECTION]


def list_instance(owner: Native, member: str, /) -> str:
    """Returns a compact ID for a collection binding within a registered list type."""
    return blake2s(repr((owner_key(owner), member)).encode(), digest_size=16).hexdigest()


def filter_flags[O: Struct](where: Option[Predicate[O]], label: Option[str], context: bpy.types.Context, ui: bpy.types.UIList, items: "bpy.types.bpy_prop_collection[O]") -> tuple[Outcome[int], ...]:
    """Computes the same original-index mask for the template and the drag."""
    flag = ui.bitflag_filter_item
    named = label.map(lambda member: bpy.types.UI_UL_list.filter_items_by_name(ui.filter_name, flag, items, member, reverse=ui.use_filter_invert)).default_value([]) or []
    match where:
        case Some(predicate):
            accepted = named or [flag] * len(items)
            hidden = ui.bitflag_item_never_show
            return tuple(eval_predicate(predicate, context, ui, item).map(lambda show: flag if show else hidden) if kept else Ok(hidden) for kept, item in zip(accepted, items, strict=True))
        case _:
            return tuple(map(Ok, named))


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


def region_index(context: bpy.types.Context, name: str, list_id: str) -> Option[Index]:
    """Binds regional selection to Blender's opening region, including in a popup."""
    return option.of_optional(context.region).map(lambda region: (region, name, list_id))


def read_index(selection: Index) -> int:
    """Reads the current active item index from either a bound RNA property or a Blender 5.4 region."""
    match selection:
        case (region, listtype_name, list_id):
            return region.active_item_index_get(listtype_name, list_id)
        case (owner, member):
            return int(getattr(owner, member))


def write_index(selection: Index, row: int) -> Outcome[None]:
    """Updates the active item index on either a bound RNA property or a Blender 5.4 region."""
    match selection:
        case (region, listtype_name, list_id):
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


def draw_list_menu(name: str, draw: RowDraw, menu: UI_MT_list_item_context_menu, context: bpy.types.Context) -> None:
    """Draws the menu rows while the clicked list is the named list."""
    seq.iter(lambda layout: draw(layout, context, context))(
        option.of_optional(getattr(menu, "layout", None)).filter(lambda _: option.of_optional(context.ui_list).filter(lambda ui: ui.bl_idname == name).is_some()).to_list()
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

    def resolve_selection(ui: bpy.types.UIList) -> Outcome[Index]:
        match active_prop:
            case Some(index_name):
                return pointer(active_key(name)).map(lambda chosen: (chosen, index_name))
            case Nothing():
                return region_index(context, name, ui.list_id).to_result_with(lambda: Fault.of(Reason.ABSENT, "bpy.context", member="region"))

    def state(ui: bpy.types.UIList, data: Struct) -> Outcome[Drag]:
        items = collection.identifier
        members: bpy.types.bpy_prop_collection[O] = getattr(data, items)
        mask = accumulated(filter_flags(where, item_name(collection), context, ui, members))

        def built(selection: Index, flags: tuple[int, ...]) -> Outcome[Drag]:
            rows = tuple(index for index, flag in enumerate(flags) if flag & ui.bitflag_filter_item) if flags else tuple(range(len(members)))
            displayed = rows[::-1] if ui.use_filter_sort_reverse else rows
            current = read_index(selection)
            return (
                Ok(displayed)
                .filter_with(lambda slots: current in slots, lambda _: Fault.of(Reason.ABSENT, items, member=current))
                .map(
                    lambda slots: Drag(origin=slots.index(current), current=current, pitch=-float(Metrics.read(context).unit), rows=slots, size=len(members), items=(data, items), selection=selection)
                )
            )

        return joined(built, resolve_selection(ui), mask)

    return joined(state, option.of_optional(context.ui_list).to_result_with(partial(Fault.of, Reason.ABSENT, "bpy.context", member="ui_list")), pointer(name))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ItemList"]
