"""Declare lists over Blender's collections and an extension's own."""

from collections.abc import Callable, Generator
from contextlib import contextmanager
from dataclasses import dataclass
from functools import partial
from hashlib import blake2s
from typing import TYPE_CHECKING

from bl_ui import UI_MT_list_item_context_menu
import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import seq

from rasm.addons.addon import Addon
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.gestures import Gesture, Travel
from rasm.addons.operators.modal import Modal
from rasm.addons.operators.operator import Call, Draw, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.registration.classes import Interface
from rasm.addons.registration.declarations import Declarations, declared_by
from rasm.addons.registration.lifetimes import hook_draw
from rasm.addons.settings.attachments import attached_property
from rasm.addons.settings.definitions import property_definitions, replaced_keywords
from rasm.addons.settings.forms import PropertyCallbacks
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.conditions import Condition
from rasm.datablocks.rna.structs import BpyStruct, path_from_context, struct_at
from rasm.datablocks.rna.values import assign
from rasm.editors.interface.buttons import Button
from rasm.editors.interface.data_paths import DataPath, owner_key, Place, ResolvedPath
from rasm.editors.interface.items import Content, drawing, Keyed
from rasm.editors.interface.panels import StructReader
from rasm.editors.theme import Metrics
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Predicate[Item: BpyStruct] = Condition | Callable[[Addon, bpy.types.Context, bpy.types.UIList, Item], Outcome[bool]]
type Index = Place | tuple[bpy.types.Region, str, str]


@dataclass(slots=True, kw_only=True)
class _Drag:
    """List rows shown when a drag began and the dragged item's place among them."""

    move: Callable[[bpy.types.Context, int, int], Outcome[None]]
    collection: Place
    size: int
    index: Index
    rows: tuple[int, ...]
    origin: int
    current: int
    pitch: float

    def travelled(self, context: bpy.types.Context, travel: Travel) -> Outcome[Option[str]]:
        slot = min(max(self.origin + round(travel.dy / self.pitch), 0), len(self.rows) - 1)
        return self.place(context, self.rows[slot]).map(lambda _: NOTHING)

    def place(self, context: bpy.types.Context, target: int) -> Outcome[None]:
        owner, name = self.collection
        try:
            if len(getattr(owner, name)) != self.size:
                return Error(Fault.of(Reason.ABSENT, owner, member=name))
            return Ok(None) if self.current == target else self.move(context, self.current, target).bind(lambda _: self._selected(target))
        except (ReferenceError, TypeError, IndexError, RuntimeError) as error:
            return Error(Fault.of(BlenderReason.REFUSED, owner, error, member=name))

    def _selected(self, target: int) -> Outcome[None]:
        self.current = target
        return write_index(self.index, target)


class UIList[Item: BpyStruct = BpyStruct](Keyed, frozen=True, kw_only=True):
    """List over a collection, with Blender's add, remove and move buttons where the extension defines the collection.

    `active` is an integer property or a pointer to the selected item. The editor region keeps the selection while it is left out.
    `cells` draw beside each item's name, `side` beside the list and `menu` in the right-click menu of a row. `absent` draws where no collection exists and `empty` under one without items.
    `tooltip`, `icon_value` and `sort_by` name properties of an item. `where` hides items, `enabled` locks them, and `filters` adds properties to the filter row for `where` to read.
    `move` reorders a collection Blender cannot, by dragging a row's grip.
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
    where: Predicate[Item] | None = None
    enabled: Predicate[Item] | None = None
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
        """Returns the reader of the selected item, for a panel drawing over it."""
        name = addon.name(bpy.types.UIList, self.key)

        def read(collection: ResolvedPath[bpy.types.CollectionProperty], index: ResolvedPath | None, context: bpy.types.Context, data: BpyStruct) -> tuple[BpyStruct, ...]:
            def picked(place: Place) -> tuple[BpyStruct, ...]:
                size = len(getattr(*place))
                slot = (
                    region_index(context, name, instance(place)).map(lambda held: min(max(read_index(held), 0), size - 1)) if index is None else index.at(context, data).map(read_index)
                ).default_value(-1)
                return tuple(struct_at(place[0], (place[1], slot), bpy.types.bpy_struct).to_list()) if 0 <= slot < size else ()

            return collection.at(context, data).map(picked).default_value(())

        return combined(self.collection.resolved(addon, bpy.types.CollectionProperty), self._index(addon)).map(lambda collection, index: partial(read, collection, index))

    def _index(self, addon: Addon, /) -> Outcome[ResolvedPath | None]:
        """Resolves the selected index, a pointer through the index property registered for it."""
        if self.active is None:
            return Ok(None)
        return combined(self.collection.resolved(addon, bpy.types.CollectionProperty), self.active.resolved(addon)).bind(
            lambda collection, active: Ok(active) if (index := self._pointer_index(addon, collection, active)) is None else index.resolved(addon, bpy.types.IntProperty)
        )

    def _pointer_index(self, addon: Addon, collection: ResolvedPath[bpy.types.CollectionProperty], active: ResolvedPath, /) -> DataPath | None:
        if isinstance(active.descriptor.prop, bpy.types.IntProperty):
            return None
        root = collection.descriptor.root
        shared = issubclass(root, bpy.types.ID) and (active.descriptor.root, active.owner) == (root, collection.owner)
        return DataPath(root if shared else bpy.types.WindowManager, addon.identifier(self.key), owner=collection.owner if shared else None)

    # --- [REGISTRATION]

    def declarations(self, addon: Addon, /) -> Outcome[Declarations]:
        """Acquires what the rows reach, the list class, its row menu and the operator that drags a row."""
        name = addon.name(bpy.types.UIList, self.key)
        paths = tuple(path for path in (self.collection, self.active) if path is not None)

        def pointer(collection: ResolvedPath[bpy.types.CollectionProperty], active: ResolvedPath) -> Declarations:
            index = self._pointer_index(addon, collection, active)
            definition = bpy.props.IntProperty(options={"HIDDEN", "SKIP_SAVE"})
            callbacks = PropertyCallbacks(get=partial(_pointed_index, collection, active), set=partial(_point, collection, active))
            return () if index is None or not isinstance(index.root, type) else (attached_property(index.root, index.path, replaced_keywords(definition, callbacks)),)

        def built(collection: ResolvedPath[bpy.types.CollectionProperty], active: ResolvedPath | None) -> Declarations:
            member = None if active is None else active.descriptor.prop.identifier if isinstance(active.descriptor.prop, bpy.types.IntProperty) else addon.identifier(self.key)
            drag = self._dragging(addon, collection, name, member) if self._draggable(collection) else None
            return (
                *(() if active is None else pointer(collection, active)),
                *(() if drag is None else (drag,)),
                Interface(partial(self._classes, addon, name, collection, drag)),
                *((Interface(lambda: self._row_menu(addon, name)),) if self.menu else ()),
            )

        active: Outcome[ResolvedPath | None] = Ok(None) if self.active is None else self.active.resolved(addon)
        content = declared_by((*paths, *self.cells, *self.side, *self.absent, *self.empty, *self.menu))
        return combined(self.collection.resolved(addon, bpy.types.CollectionProperty), active).map(built).map(lambda classes: (*content, *classes))

    def _draggable(self, collection: ResolvedPath[bpy.types.CollectionProperty], /) -> bool:
        return self.move is not None or collection.descriptor.prop.is_runtime

    @contextmanager
    def _row_menu(self, addon: Addon, name: str, /) -> Generator[Outcome[None]]:
        def shown(draw: Draw[BpyStruct], menu: UI_MT_list_item_context_menu, context: bpy.types.Context) -> None:
            if (ui := context.ui_list) is not None and ui.bl_idname == name and (layout := getattr(menu, "layout", None)) is not None:
                draw(layout, context, context, addon)

        match drawing(addon, self.menu):
            case Ok(draw):
                remove = hook_draw(UI_MT_list_item_context_menu, partial(shown, draw))
                try:
                    yield Ok(None)
                finally:
                    remove()
            case Error(faults):
                yield Error(faults)

    # --- [DRAWING]

    def drawn(self, addon: Addon, /) -> Outcome[Draw[BpyStruct]]:
        """Resolves the collection, its selection and the controls around it once."""
        collection = self.collection.resolved(addon, bpy.types.CollectionProperty)
        tooltip = collection.bind(lambda found: _item_property(found.descriptor.prop, self.tooltip, bpy.types.StringProperty))
        around = combined(drawing(addon, self.side), drawing(addon, self.absent), drawing(addon, self.empty)).outcome
        return combined(collection, self._index(addon), tooltip, around).map(partial(partial, self._shown))

    def _shown(
        self,
        collection: ResolvedPath[bpy.types.CollectionProperty],
        index: ResolvedPath | None,
        tooltip: bpy.types.StringProperty | None,
        around: tuple[Draw[BpyStruct], Draw[BpyStruct], Draw[BpyStruct]],
        layout: bpy.types.UILayout,
        context: bpy.types.Context,
        data: BpyStruct,
        addon: Addon,
    ) -> None:
        side, absent, empty = around
        selection = Some((None, "")) if index is None else index.at(context, data)
        match collection.at(context, data), selection:
            case Some((owner, name)), Some((active, member)):
                occupied = bool(getattr(owner, name))
                paths = tuple(path for held, held_name in ((owner, name), (active, member)) if held is not None for path in path_from_context(held, held_name).to_list())
                native = collection.descriptor.prop.is_runtime and self.move is None and len(paths) == 2
                row = layout.row()
                row.template_list(
                    addon.name(bpy.types.UIList, self.key),
                    instance((owner, name)),
                    owner,
                    name,
                    active,
                    member,
                    item_dyntip_propname="" if tooltip is None else tooltip.identifier,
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

    def _classes(self, addon: Addon, name: str, collection: ResolvedPath[bpy.types.CollectionProperty], drag: Operator | None, /) -> Outcome[tuple[type[bpy.types.UIList], ...]]:
        prop, title = collection.descriptor.prop, _title(collection.descriptor.prop)
        reports = addon.log
        grip = None if drag is None else Button(drag, text="", icon="GRIP", emboss=False)

        def classed(cells: Draw[BpyStruct], icons: bpy.types.IntProperty | None, order: bpy.types.Property | None) -> tuple[type[bpy.types.UIList], ...]:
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
                row.enabled = reports.to_option(self._held(self.enabled, addon, context, ui, item)).default_value(value=False)
                value = icon if icons is None else getattr(item, icons.identifier)
                if title is None:
                    row.label(text="", icon_value=value)
                else:
                    row.prop(item, title, text="", emboss=False, icon_value=value)
                if ui.layout_type != "DEFAULT":
                    return
                cells(row, context, item, addon)
                selection = region_index(context, name, ui.list_id) if active is None else Some((active, active_name))
                if grip is not None and selection.map(read_index).default_value(-1) == index:
                    row.context_pointer_set(name, data)
                    if active is not None:
                        row.context_pointer_set(f"{name}_active", active)
                    grip.draw(row, context, addon)

            def filter_items(ui: bpy.types.UIList, context: bpy.types.Context, data: BpyStruct, member: str) -> tuple[list[int], list[int]]:
                items: bpy.types.bpy_prop_collection[Item] = getattr(data, member)
                flags = [reports.to_option(held).default_value(ui.bitflag_item_never_show) for held in self._flags(addon, context, ui, items, title)]
                if ui.use_filter_sort_lock:
                    return flags, []
                if ui.use_filter_sort_alpha and title is not None:
                    return flags, bpy.types.UI_UL_list.sort_items_by_name(items, title)  # ty: ignore[invalid-explicit-return]
                ranks = [] if order is None else [(position, *_rank(order, item)) for position, item in enumerate(items)]
                return flags, bpy.types.UI_UL_list.sort_items_helper(ranks, lambda rank: rank[1:]) if ranks else []  # ty: ignore[invalid-explicit-return]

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

            filtering = {"filter_items": filter_items} if drag is not None or self.where is not None or order is not None else {}
            declared = {} if self.filters is None else {"__annotations__": property_definitions(self.filters), "draw_filter": draw_filter}
            return (type(name, (bpy.types.UIList,), {"bl_idname": name, "draw_item": draw_item, **filtering, **declared}),)

        return combined(drawing(addon, self.cells), _item_property(prop, self.icon_value, bpy.types.IntProperty), _item_property(prop, self.sort_by, bpy.types.Property)).map(classed)

    # --- [FILTERING]

    def _flags(self, addon: Addon, context: bpy.types.Context, ui: bpy.types.UIList, items: "bpy.types.bpy_prop_collection[Item]", title: str | None, /) -> tuple[Outcome[int], ...]:
        shown, hidden = ui.bitflag_filter_item, ui.bitflag_item_never_show
        named = [] if title is None else bpy.types.UI_UL_list.filter_items_by_name(ui.filter_name, shown, items, title, reverse=ui.use_filter_invert) or []
        if self.where is None:
            return tuple(map(Ok, named))
        return tuple(
            self._held(self.where, addon, context, ui, item).map(lambda held: shown if held else hidden) if kept else Ok(hidden)
            for kept, item in zip(named or [shown] * len(items), items, strict=True)
        )

    @staticmethod
    def _held(predicate: Predicate[Item] | None, addon: Addon, context: bpy.types.Context, ui: bpy.types.UIList, item: Item, /) -> Outcome[bool]:
        match predicate:
            case None:
                return Ok(True)
            case Condition():
                return Ok(predicate.holds(context, Some(item)))
            case _:
                return predicate(addon, context, ui, item)

    # --- [DRAGGING]

    def _dragging(self, addon: Addon, collection: ResolvedPath[bpy.types.CollectionProperty], name: str, member: str | None, /) -> Operator:
        prop = collection.descriptor.prop

        def published(context: bpy.types.Context, key: str) -> Outcome[BpyStruct]:
            found: BpyStruct | None = try_downcast(bpy.types.bpy_struct, getattr(context, key, None))
            return option.of_optional(found).to_result_with(partial(Fault.of, Reason.ABSENT, "bpy.context", member=key))

        def moved(owner: BpyStruct, context: bpy.types.Context, start: int, target: int) -> Outcome[None]:
            if self.move is not None:
                return self.move(addon, context, start, target)
            getattr(owner, prop.identifier).move(start, target)
            return Ok(None)

        def began(context: bpy.types.Context, _travel: Travel) -> Outcome[_Drag]:
            def held(ui: bpy.types.UIList, owner: BpyStruct) -> Outcome[_Drag]:
                items = getattr(owner, prop.identifier)
                index: Outcome[Index] = (
                    region_index(context, name, ui.list_id).to_result_with(partial(Fault.of, Reason.ABSENT, "bpy.context", member="region"))
                    if member is None
                    else published(context, f"{name}_active").map(lambda active: (active, member))
                )

                def ready(selection: Index, flags: tuple[int, ...]) -> Outcome[_Drag]:
                    rows = tuple(position for position, flag in enumerate(flags) if flag & ui.bitflag_filter_item) if flags else tuple(range(len(items)))
                    displayed, current = rows[::-1] if ui.use_filter_sort_reverse else rows, read_index(selection)
                    if current not in displayed:
                        return Error(Fault.of(Reason.ABSENT, prop.identifier, member=current))
                    return Ok(
                        _Drag(
                            move=partial(moved, owner),
                            collection=(owner, prop.identifier),
                            size=len(items),
                            index=selection,
                            rows=displayed,
                            origin=displayed.index(current),
                            current=current,
                            pitch=-float(Metrics.read(context).unit),
                        )
                    )

                return combined(index, accumulated(self._flags(addon, context, ui, items, _title(prop)))).bind(ready)

            listed = option.of_optional(context.ui_list).to_result_with(partial(Fault.of, Reason.ABSENT, "bpy.context", member="ui_list"))
            return combined(listed, published(context, name)).bind(held)

        def drag_item(_call: Call) -> Outcome[OperatorResult]:
            """Drag the active item to another row. Escape puts it back."""
            return Ok(Finished())

        modal = Modal(
            gesture=Gesture.DRAG_Y, begin=began, preview=lambda context, drag, travel: drag.travelled(context, travel), restore=lambda context, drag: drag.place(context, drag.rows[drag.origin])
        )
        return Operator(run=drag_item, invoke=modal, options=frozenset({"INTERNAL", "UNDO"}), key=f"{self.key}_drag")


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [INDICES]


def instance(collection: Place, /) -> str:
    """Returns the list id that keeps filter, sort and size apart for each collection one list class draws."""
    owner, name = collection
    return blake2s(repr((owner_key(owner), name)).encode(), digest_size=16).hexdigest()


def region_index(context: bpy.types.Context, name: str, list_id: str, /) -> Option[Index]:
    """Returns the selection the context's region keeps for a list."""
    return option.of_optional(context.region).map(lambda region: (region, name, list_id))


def read_index(index: Index, /) -> int:
    """Reads the selected index from its property or region."""
    match index:
        case (region, name, list_id):
            return region.active_item_index_get(name, list_id)
        case (owner, member):
            return int(getattr(owner, member))


def write_index(index: Index, row: int, /) -> Outcome[None]:
    """Writes the selected index to its property or region."""
    match index:
        case (region, name, list_id):
            try:
                region.active_item_index_set(name, list_id, row)
            except (RuntimeError, ReferenceError, TypeError) as error:
                return Error(Fault.of(BlenderReason.REFUSED, region, error, member=name))
            return Ok(None)
        case (owner, member):
            return assign(owner, member, row).map_error(partial(Fault.of, BlenderReason.REFUSED, member)).map(lambda _: None)


def _pointed_index(collection: ResolvedPath[bpy.types.CollectionProperty], active: ResolvedPath, owner: BpyStruct) -> int:
    items, pointer = (place.map(lambda found: getattr(*found)) for place in (collection.at(bpy.context, owner), active.at(bpy.context, owner)))
    return next((index for members in items.to_list() for held in pointer.to_list() for index, item in enumerate(members) if item == held), -1)


def _point(collection: ResolvedPath[bpy.types.CollectionProperty], active: ResolvedPath, owner: BpyStruct, index: int) -> None:
    for members in collection.at(bpy.context, owner).map(lambda place: getattr(*place)).to_list():
        for holder, name in active.at(bpy.context, owner).to_list():
            if index < len(members):
                setattr(holder, name, members[index] if index >= 0 else None)


# --- [ITEMS]


def _title(collection: bpy.types.CollectionProperty, /) -> str | None:
    named = None if collection.fixed_type is None else collection.fixed_type.name_property
    return None if named is None else named.identifier


def _item_property[P: bpy.types.Property](collection: bpy.types.CollectionProperty, name: str | None, kind: type[P], /) -> Outcome[P | None]:
    schema = collection.fixed_type
    found = None if name is None or schema is None else try_downcast(kind, schema.properties.get(name))
    return Error(Fault.of(Reason.ABSENT, collection, member=name)) if found is None and name is not None else Ok(found)


def _rank(prop: bpy.types.Property, item: BpyStruct, /) -> tuple[bool, object]:
    held = getattr(item, prop.identifier, None)
    value = prop.enum_items.find(held) if isinstance(prop, bpy.types.EnumProperty) and isinstance(held, str) else held
    return value is None, 0 if value is None else value


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["UIList"]
