"""Declare lists over Blender's collections and an extension's own."""

from collections.abc import Callable, Iterable
from dataclasses import dataclass
from functools import partial
from hashlib import blake2s
from typing import override, TYPE_CHECKING

from bl_ui import UI_MT_list_item_context_menu
import bpy
from cachetools import LRUCache
from expression import Error, identity, NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import seq

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.items import Content, drawing
from rasm.addons.layout.properties import DataPath, owner_key, Place, ResolvedPath
from rasm.addons.menus import Append
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.gestures import Gesture, Travel
from rasm.addons.operators.modal import Modal
from rasm.addons.operators.operator import Call, Draw, Operator
from rasm.addons.panels import StructReader
from rasm.addons.registration.classes import Interface
from rasm.addons.registration.declarations import Declarations, declared_by, Keyed
from rasm.addons.settings.attachments import attached_property
from rasm.addons.settings.definitions import property_definitions, PropertyCallbacks, replaced_keywords
from rasm.addons.theme import Metrics
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.rna.conditions import Condition
from rasm.datablocks.rna.structs import BpyStruct, path_from_context
from rasm.records.faults import combined, Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Filter[Item: BpyStruct] = Callable[[Addon, bpy.types.Context, bpy.types.UIList, bpy.types.bpy_prop_collection[Item]], Outcome[Iterable[bool]]]
type Index = Place | tuple[bpy.types.Region, str, str]


@dataclass(slots=True, kw_only=True)
class _Drag:
    """Rows shown when a drag began and the dragged item's place among them."""

    move: Callable[[bpy.types.Context, int, int], Outcome[None]]
    rows: int
    origin: int
    current: int
    pitch: float

    def moved(self, context: bpy.types.Context, travel: int = 0) -> Outcome[None]:
        """Takes the item to the row a distance leads to, its first one by default."""
        target = min(max(self.origin + round(travel / self.pitch), 0), self.rows - 1)

        def kept(_: None) -> None:
            self.current = target

        return Ok(None) if target == self.current else bpy_call("list", self.move, context, self.current, target).bind(identity).map(kept)


class _RowMenu(Condition, frozen=True, kw_only=True):
    """Holds in the right-click menu of a row of one list."""

    name: str

    @override
    def holds(self, context: bpy.types.Context, item: BpyStruct | None = None) -> bool:
        return (ui := context.ui_list) is not None and ui.bl_idname == self.name

    @property
    @override
    def message(self) -> str:
        return "a row of the list"


class UIList[Item: BpyStruct = BpyStruct](Keyed, frozen=True, kw_only=True):
    """List over a collection, with Blender's add, remove and move buttons where the extension defines the collection.

    `active` is an integer property or a pointer to the selected item. The editor region keeps the selection while it is left out.
    `cells` draw beside each item's name, `side` beside the list and `menu` in the right-click menu of a row. `absent` draws where no collection exists and `empty` under one without items.
    `tooltip`, `icon_value` and `sort_by` name properties of an item. `where` returns whether each item of the collection shows, read once a redraw, and `filters` adds properties to the filter row for it.
    `enabled` locks a row, and `move` reorders a collection Blender cannot, by dragging a row's grip.
    """

    collection: DataPath
    active: DataPath | None = None
    cells: tuple[Content, ...] = ()
    side: tuple[Content, ...] = ()
    menu: tuple[Content, ...] = ()
    absent: tuple[Content, ...] = ()
    empty: tuple[Content, ...] = ()
    tooltip: str | None = None
    icon_value: str | None = None
    sort_by: str | None = None
    where: Filter[Item] | None = None
    enabled: Condition | None = None
    filters: type[bpy.types.PropertyGroup] | None = None
    move: Callable[[Addon, bpy.types.Context, int, int], Outcome[None]] | None = None
    insertion_operators: bool = True
    move_operators: bool = True
    rows: int | None = None
    maxrows: int = 5
    columns: int = 9
    layout_type: "rna_enums.UilistLayoutTypeItems" = "DEFAULT"
    sort_reverse: bool = False
    sort_lock: bool = False

    # --- [SELECTION]

    def selected(self, addon: Addon, /) -> Outcome[StructReader]:
        """Returns the reader of the selected item, as `Panel.data` takes it."""
        name = addon.name(bpy.types.UIList, self.key)

        def read(collection: ResolvedPath[bpy.types.CollectionProperty], active: ResolvedPath | None, context: bpy.types.Context, data: BpyStruct) -> tuple[BpyStruct, ...]:
            for place in collection.at(context, data).to_list():
                items = getattr(*place)
                index = region_index(context, name, list_id(place)).map(read_index) if active is None else active.at(context, data).map(lambda held: getattr(*held))
                chosen: int | BpyStruct | None = index.to_optional()
                if isinstance(chosen, bpy.types.bpy_struct):
                    return (chosen,)
                if chosen is not None and len(items) and (active is None or 0 <= chosen < len(items)):
                    return (items[min(max(chosen, 0), len(items) - 1)],)
            return ()

        return combined(self.collection.resolved(addon, bpy.types.CollectionProperty), self._active(addon)).map(lambda collection, active: partial(read, collection, active))

    def _active(self, addon: Addon, /) -> Outcome[ResolvedPath | None]:
        return Ok(None) if self.active is None else self.active.resolved(addon)

    def _index_path(self, addon: Addon, collection: ResolvedPath[bpy.types.CollectionProperty], active: ResolvedPath, /) -> DataPath | None:
        """Returns the index property the list registers over a pointer, on the data-block holding both or on the window manager."""
        if isinstance(active.descriptor.prop, bpy.types.IntProperty):
            return None
        root = collection.descriptor.root
        shared = issubclass(root, bpy.types.ID) and (active.descriptor.root, active.owner) == (root, collection.owner)
        return DataPath(root if shared else bpy.types.WindowManager, addon.identifier(self.key), owner=collection.owner if shared else None)

    # --- [REGISTRATION]

    def declarations(self, addon: Addon, /) -> Outcome[Declarations]:
        """Acquires what the rows reach, the list class, its row menu and the operator that drags a row."""
        name = addon.name(bpy.types.UIList, self.key)

        def built(collection: ResolvedPath[bpy.types.CollectionProperty], active: ResolvedPath | None) -> Declarations:
            index = None if active is None else self._index_path(addon, collection, active)
            pointed = () if index is None or active is None or not isinstance(index.root, type) else (attached_property(index.root, index.path, _pointer_index(collection, active)),)
            drag = self._dragging(addon, collection, name) if self._draggable(collection) else None
            menu = (Append(target=UI_MT_list_item_context_menu, items=self.menu, condition=_RowMenu(name=name)),) if self.menu else ()
            return (*pointed, *(() if drag is None else (drag,)), Interface(lambda: self._class(addon, name, collection, drag).map(lambda kind: (kind,))), *menu)

        content = declared_by((self.collection, self.active, *self.cells, *self.side, *self.absent, *self.empty))
        return combined(self.collection.resolved(addon, bpy.types.CollectionProperty), self._active(addon)).map(built).map(lambda classes: (*content, *classes))

    def _draggable(self, collection: ResolvedPath[bpy.types.CollectionProperty], /) -> bool:
        return self.move is not None or collection.descriptor.prop.is_runtime

    # --- [DRAWING]

    def drawn(self, addon: Addon, /) -> Outcome[Draw[BpyStruct]]:
        """Resolves the collection, its selection and the controls around it once."""
        collection = self.collection.resolved(addon, bpy.types.CollectionProperty)
        tooltip = collection.bind(lambda found: _item_property(found.descriptor.prop, self.tooltip, bpy.types.StringProperty))
        around = tuple(drawing(addon, items) for items in (self.side, self.absent, self.empty))

        def indexed(found: ResolvedPath[bpy.types.CollectionProperty], active: ResolvedPath | None) -> Outcome[ResolvedPath | None]:
            path = None if active is None else self._index_path(addon, found, active)
            return Ok(active) if path is None else path.resolved(addon, bpy.types.IntProperty)

        index = combined(collection, self._active(addon)).bind(indexed)
        return combined(collection, index, tooltip).map(lambda found, active, tip: partial(self._shown, found, active, "" if tip is None else tip.identifier, *around))

    def _shown(
        self,
        collection: ResolvedPath[bpy.types.CollectionProperty],
        index: ResolvedPath | None,
        tooltip: str,
        side: Draw[BpyStruct],
        absent: Draw[BpyStruct],
        empty: Draw[BpyStruct],
        layout: bpy.types.UILayout,
        context: bpy.types.Context,
        data: BpyStruct,
        addon: Addon,
    ) -> None:
        match collection.at(context, data), Some((None, "")) if index is None else index.at(context, data):
            case Some((owner, name)), Some((active, member)):
                occupied = bool(getattr(owner, name))
                paths = tuple(path for held, held_name in ((owner, name), (active, member)) if held is not None for path in path_from_context(held, held_name).to_list())
                native = collection.descriptor.prop.is_runtime and self.move is None and len(paths) == 2
                row = layout.row()
                row.template_list(
                    addon.name(bpy.types.UIList, self.key),
                    list_id((owner, name)),
                    owner,
                    name,
                    active,
                    member,
                    item_dyntip_propname=tooltip,
                    rows=self.rows if self.rows is not None else (4 if occupied else 1) if native else 5,
                    maxrows=self.maxrows,
                    type=self.layout_type,
                    columns=self.columns,
                    sort_reverse=self.sort_reverse,
                    sort_lock=self.sort_lock or self._draggable(collection),
                )
                buttons = row.column(align=True)
                if native:
                    self._entry_buttons(buttons, context, addon, dict(zip(("list_path", "active_index_path"), paths, strict=True)), occupied=occupied)
                side(buttons, context, data, addon)
                if not occupied:
                    empty(layout, context, data, addon)
            case Some(), _:
                pass
            case _:
                absent(layout, context, data, addon)

    def _entry_buttons(self, column: bpy.types.UILayout, context: bpy.types.Context, addon: Addon, paths: dict[str, str], /, *, occupied: bool) -> None:
        if self.insertion_operators:
            Button(OperatorCall(bpy.ops.uilist.entry_add, paths), text="", icon="ADD").draw(column, context, addon)
            removal = column.column(align=True)
            removal.enabled = occupied
            Button(OperatorCall(bpy.ops.uilist.entry_remove, paths), text="", icon="REMOVE").draw(removal, context, addon)
            column.separator()
        if self.move_operators and occupied:
            Button(OperatorCall(bpy.ops.uilist.entry_move, {**paths, "direction": "UP"}), text="", icon="TRIA_UP").draw(column, context, addon)
            Button(OperatorCall(bpy.ops.uilist.entry_move, {**paths, "direction": "DOWN"}), text="", icon="TRIA_DOWN").draw(column, context, addon)

    # --- [CLASS]

    def _class(self, addon: Addon, name: str, collection: ResolvedPath[bpy.types.CollectionProperty], drag: Operator | None, /) -> Outcome[type[bpy.types.UIList]]:
        prop, title, cells = collection.descriptor.prop, _title(collection.descriptor.prop), drawing(addon, self.cells)
        grip = None if drag is None else Button(drag, text="", icon="GRIP", emboss=False)

        def classed(icons: bpy.types.IntProperty | None, order: bpy.types.Property | None) -> type[bpy.types.UIList]:
            def draw_item(
                ui: bpy.types.UIList,
                context: bpy.types.Context,
                layout: bpy.types.UILayout,
                data: BpyStruct,
                item: Item,
                icon: int,
                active: BpyStruct | None,
                active_name: str,
                index: int = 0,
                _flags: int = 0,
            ) -> None:
                row = layout.row(align=True)
                row.enabled = self.enabled is None or self.enabled.holds(context, item)
                value = icon if icons is None else getattr(item, icons.identifier)
                if title is None:
                    row.label(text="", icon_value=value)
                else:
                    row.prop(item, title.identifier, text="", emboss=False, icon_value=value)
                if ui.layout_type != "DEFAULT":
                    return
                cells(row, context, item, addon)
                selection = region_index(context, name, ui.list_id) if active is None else Some((active, active_name))
                if grip is not None and selection.map(read_index).default_value(-1) == index:
                    row.context_pointer_set(name, data)
                    if active is not None:
                        row.context_pointer_set(f"{name}_active", active)
                        row.context_string_set(f"{name}_index", active_name)
                    grip.draw(row, context, addon)

            def filter_items(ui: bpy.types.UIList, context: bpy.types.Context, data: BpyStruct, member: str) -> tuple[list[int], list[int]]:
                items: bpy.types.bpy_prop_collection[Item] = getattr(data, member)
                size, rows, ranked = len(items), self._rows(addon, context, ui, items, title), title if ui.use_filter_sort_alpha else order
                flags = [ui.bitflag_item_never_show] * size if len(rows) < size else []
                for row in rows if flags else ():
                    flags[row] = ui.bitflag_filter_item
                if ui.use_filter_sort_lock or ranked is None:
                    return flags, []
                held, places = items[:], [0] * size
                for place, row in enumerate(sorted(rows, key=lambda row: _rank(ranked, held[row]))):
                    places[row] = place
                return flags, places

            def draw_filter(ui: bpy.types.UIList, _context: bpy.types.Context, layout: bpy.types.UILayout) -> None:
                line = layout.row()
                names = line.row(align=True)
                names.prop(ui, "filter_name", text="", icon="VIEWZOOM", placeholder="Search")
                names.prop(ui, "use_filter_invert", toggle=True, icon_only=True, icon="ARROW_LEFTRIGHT")
                if not ui.use_filter_sort_lock:
                    sorts = line.row(align=True)
                    sorts.prop(ui, "use_filter_sort_alpha", toggle=True, icon_only=True)
                    sorts.prop(ui, "use_filter_sort_reverse", toggle=True, icon_only=True, icon="SORT_DESC" if ui.use_filter_sort_reverse else "SORT_ASC")
                seq.iter(partial(layout.prop, ui))(() if self.filters is None else property_definitions(self.filters))

            filtering = {"filter_items": filter_items} if self.where is not None or order is not None else {}
            declared = {} if self.filters is None else {"__annotations__": property_definitions(self.filters), "draw_filter": draw_filter}
            return type(name, (bpy.types.UIList,), {"bl_idname": name, "draw_item": draw_item, **filtering, **declared})

        return combined(_item_property(prop, self.icon_value, bpy.types.IntProperty), _item_property(prop, self.sort_by, bpy.types.Property)).map(classed)

    def _rows(self, addon: Addon, context: bpy.types.Context, ui: bpy.types.UIList, items: "bpy.types.bpy_prop_collection[Item]", title: bpy.types.Property | None, /) -> tuple[int, ...]:
        """Returns the items that `where` and the typed name leave, none where the filter refuses."""
        size = len(items)
        named = [] if title is None else bpy.types.UI_UL_list.filter_items_by_name(ui.filter_name, 1, items, title.identifier, reverse=ui.use_filter_invert) or []
        held = [True] * size if self.where is None else addon.log.to_option(bpy_call(ui.bl_idname, self.where, addon, context, ui, items).bind(identity)).default_value(())
        return tuple(row for row, shown in zip(range(size), held, strict=False) if shown and (not named or named[row]))

    # --- [DRAGGING]

    def _dragging(self, addon: Addon, collection: ResolvedPath[bpy.types.CollectionProperty], name: str, /) -> Operator:
        prop = collection.descriptor.prop

        def moved(owner: BpyStruct, size: int, index: Index, shown: frozenset[int], step: int, context: bpy.types.Context, start: int, target: int) -> Outcome[None]:
            """Moves an item between two rows, whose items are found again after each move, as an item can take others along."""
            items = getattr(owner, prop.identifier)
            if len(items) != size:
                return Error(Fault.of(Reason.ABSENT, owner, member=prop.identifier))

            def rows() -> tuple[int, ...]:
                return tuple(row for row, item in enumerate(items) if item.as_pointer() in shown)[::step]

            source, end = (rows()[row] for row in (start, target))
            return (Ok(items.move(source, end)) if self.move is None else self.move(addon, context, source, end)).map(lambda _: write_index(index, rows()[target]))

        def began(context: bpy.types.Context, _travel: Travel) -> Outcome[_Drag]:
            ui, owner, active = context.ui_list, getattr(context, name, None), getattr(context, f"{name}_active", None)
            stored: Index | None = None if active is None else (active, str(getattr(context, f"{name}_index")))
            index = region_index(context, name, "" if ui is None else ui.list_id).to_optional() if stored is None else stored
            if ui is None or owner is None or index is None:
                return Error(Fault.of(Reason.ABSENT, "bpy.context", member="ui_list"))
            items = getattr(owner, prop.identifier)
            shown, current = self._rows(addon, context, ui, items, _title(prop)), read_index(index)
            step = -1 if ui.use_filter_sort_reverse else 1
            if current not in shown:
                return Error(Fault.of(Reason.ABSENT, prop.identifier, member=current))
            slot, held = shown[::step].index(current), frozenset(items[row].as_pointer() for row in shown)
            return Ok(_Drag(move=partial(moved, owner, len(items), index, held, step), rows=len(shown), origin=slot, current=slot, pitch=-float(Metrics.read(context).unit)))

        def drag_item(_call: Call) -> None:
            """Drag the active item to another row. Escape puts it back."""

        modal = Modal(
            gesture=Gesture.DRAG_Y, begin=began, preview=lambda context, drag, travel: drag.moved(context, travel.dy).map(lambda _: NOTHING), restore=lambda context, drag: drag.moved(context)
        )
        return Operator(run=drag_item, invoke=modal, options=frozenset({"INTERNAL", "UNDO"}), key=f"{self.key}_drag")


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [INDICES]


def list_id(collection: Place, /) -> str:
    """Returns the id that keeps filter, sort and size apart for each collection one list class draws."""
    owner, name = collection
    return blake2s(repr((owner_key(owner), name)).encode(), digest_size=16).hexdigest()


def region_index(context: bpy.types.Context, name: str, listed: str, /) -> Option[Index]:
    """Returns the selection a list keeps in its region, the popup's own where nothing else holds one."""
    return option.of_optional(context.region or context.region_popup).map(lambda region: (region, name, listed))


def read_index(index: Index, /) -> int:
    """Reads the selected index from its property or region."""
    match index:
        case (region, name, listed):
            return region.active_item_index_get(name, listed)
        case (owner, member):
            return int(getattr(owner, member))


def write_index(index: Index, row: int, /) -> None:
    """Writes the selected index to its property or region."""
    match index:
        case (region, name, listed):
            region.active_item_index_set(name, listed, row)
        case (owner, member):
            setattr(owner, member, row)


def _pointer_index(collection: ResolvedPath[bpy.types.CollectionProperty], active: ResolvedPath, /) -> bpy.props._PropertyDeferred:
    """Defines the index of the item a pointer holds. It is remembered per item and checked at each read, as Blender reads it for every row it draws."""
    known: LRUCache[int, int] = LRUCache(64)

    def items(owner: BpyStruct) -> "Option[bpy.types.bpy_prop_collection[BpyStruct]]":
        return collection.at(bpy.context, owner).map(lambda place: getattr(*place))

    def get(owner: BpyStruct) -> int:
        for members in items(owner).to_list():
            for held in active.at(bpy.context, owner).to_list():
                item: BpyStruct | None = getattr(*held)
                if item is None:
                    return -1
                address = item.as_pointer()
                index = known.get(address, 0)
                if index >= len(members) or members[index] != item:
                    index = known[address] = next((row for row, member in enumerate(members) if member == item), len(members))
                return index if index < len(members) else -1
        return -1

    def point(owner: BpyStruct, index: int) -> None:
        for members in items(owner).filter(lambda held: index < len(held)).to_list():
            for holder, name in active.at(bpy.context, owner).to_list():
                setattr(holder, name, members[index] if index >= 0 else None)

    return replaced_keywords(bpy.props.IntProperty(options={"HIDDEN", "SKIP_SAVE"}), PropertyCallbacks(get=get, set=point))


# --- [ITEMS]


def _title(collection: bpy.types.CollectionProperty, /) -> bpy.types.Property | None:
    return None if collection.fixed_type is None else collection.fixed_type.name_property


def _item_property[P: bpy.types.Property](collection: bpy.types.CollectionProperty, name: str | None, kind: type[P], /) -> Outcome[P | None]:
    schema = collection.fixed_type
    found = None if name is None or schema is None else try_downcast(kind, schema.properties.get(name))
    return Error(Fault.of(Reason.ABSENT, collection, member=name)) if found is None and name is not None else Ok(found)


def _rank(prop: bpy.types.Property, item: BpyStruct, /) -> tuple[bool, object]:
    """Orders an item by a property, text without its case, an enum in the order of its items and an item without a value last."""
    held = getattr(item, prop.identifier, None)
    value = prop.enum_items.find(held) if isinstance(prop, bpy.types.EnumProperty) and isinstance(held, str) else held.casefold() if isinstance(held, str) else held
    return value is None, 0 if value is None else value


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["UIList"]
