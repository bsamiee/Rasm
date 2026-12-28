"""Bind native UI lists and their row controls to Blender collections."""

import builtins
from collections.abc import Callable, Generator
from contextlib import contextmanager
from functools import partial
from types import MappingProxyType

from bl_ui import UI_MT_list_item_context_menu
import bpy
from expression import Error, NOTHING, Nothing, Ok, Option, option, Some, try_downcast
from expression.collections import seq

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.placements import Placement
from rasm.addons.commands.results import Answer, Done
from rasm.addons.input.gestures import Gesture
from rasm.addons.input.modal import Modal
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.acquisitions import Classes, hook_draw, Tier
from rasm.addons.registration.declarations import acquired_rows, Acquisitions, Declaration
from rasm.addons.registration.forms import Callbacks, pointed
from rasm.addons.settings.attachments import Attached, Attachment
from rasm.datablocks.operators import OperatorFunction
from rasm.datablocks.rna.definitions import annotated, replaced_keywords
from rasm.datablocks.rna.paths import rna
from rasm.datablocks.rna.structs import BpyStruct, path_from_context, RnaOwner
from rasm.editors.layout.buttons import draw_button, operator_button
from rasm.editors.layout.controls import Property
from rasm.editors.layout.lists.drag import active_key, drag_began, Move, supports_dragging
from rasm.editors.layout.lists.filtering import eval_predicate, filter_flags, item_name, Predicate, ranked_item
from rasm.editors.layout.lists.selection import list_instance, picked_item, read_index, region_index, selected_index, write_selected
from rasm.editors.layout.members import At, Member, ResolvedMember
from rasm.editors.layout.rows import ConditionalRow, FUNCTIONS, joined_draws, Keywords, realized, RowContent, RowDraw
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier

# --- [TYPES] ----------------------------------------------------------------------------

type Selection = tuple[Member[type[BpyStruct]], Option[ResolvedMember]]


class ItemList[G: bpy.types.PropertyGroup = bpy.types.PropertyGroup, Item: BpyStruct = BpyStruct](ConditionalRow, frozen=True, kw_only=True):
    """Draws a host collection with region-owned selection when `active` is omitted."""

    key: Identifier
    collection: Member
    active: Option[Member] = NOTHING
    attachment: Option[Attachment[G]] = NOTHING
    cells: tuple[RowContent, ...] = ()
    side: tuple[RowContent, ...] = ()
    absent: tuple[RowContent, ...] = ()
    menu: tuple[RowContent, ...] = ()
    tip: Option[str] = NOTHING
    order: Option[str] = NOTHING
    icon: Option[str] = NOTHING
    where: Option[Predicate[Item]] = NOTHING
    enabled: Option[Predicate[Item]] = NOTHING
    move: Option[Move] = NOTHING
    filters: Option[builtins.type[bpy.types.PropertyGroup]] = NOTHING
    keywords: Keywords = MappingProxyType({})

    @property
    def children(self) -> tuple[RowContent, ...]:
        """Cell, side, absent, and menu rows."""
        return (*self.cells, *self.side, *self.absent, *self.menu)

    @property
    def _drag_key(self) -> Identifier:
        """Key of the drag operator."""
        return f"{self.key}_drag"

    # --- [SELECTION]

    def picked(self, identity: Identity) -> Outcome[Callable[[BpyStruct, bpy.types.Context], tuple[BpyStruct, ...]]]:
        """Reads the selected item at the drawing holder."""
        name = identity.name(bpy.types.UIList, self.key)

        return self._selection(identity).map(lambda parts: partial(picked_item, name, *parts))

    def _selection(self, identity: Identity, /) -> Outcome[tuple[ResolvedMember[bpy.types.CollectionProperty], Option[ResolvedMember[bpy.types.IntProperty]]]]:
        """Binds the selected index after the attachment tier has opened."""

        def selected(
            parts: tuple[ResolvedMember[bpy.types.CollectionProperty], Option[Selection]],
        ) -> Outcome[tuple[ResolvedMember[bpy.types.CollectionProperty], Option[ResolvedMember[bpy.types.IntProperty]]]]:
            collection, selection = parts
            index = selection.starmap(lambda member, _: member.resolved(bpy.types.IntProperty).map(Some)).default_value(Ok(NOTHING))
            return combined(Ok(collection), index).outcome

        return self._resolved(identity).bind(selected)

    def _resolved(self, identity: Identity) -> Outcome[tuple[ResolvedMember[bpy.types.CollectionProperty], Option[Selection]]]:
        """Resolves the collection and any bound selection members."""

        def resolved(listing: Member[type[BpyStruct]], pointing: Option[Member[type[BpyStruct]]]) -> Outcome[tuple[ResolvedMember[bpy.types.CollectionProperty], Option[Selection]]]:
            selection = pointing.map(lambda member: member.resolved().map(lambda bound: Some(self._index(identity, listing, member, bound)))).default_value(Ok(NOTHING))
            return combined(listing.resolved(bpy.types.CollectionProperty), selection).outcome

        pointing: Outcome[Option[Member[type[BpyStruct]]]] = self.active.map(lambda member: member.located(identity).map(Some)).default_value(Ok(NOTHING))
        return combined(self.collection.located(identity), pointing).bind(resolved)

    def _index(self, identity: Identity, listing: Member[type[BpyStruct]], pointing: Member[type[BpyStruct]], bound: ResolvedMember) -> Selection:
        """Uses an integer member directly and gives pointer selection a native index property."""
        if isinstance(bound.descriptor.prop, bpy.types.IntProperty):
            return pointing, NOTHING
        shared = issubclass(listing.root, bpy.types.ID) and (pointing.root, pointing.reach) == (listing.root, listing.reach)
        owner = (listing.root, listing.reach) if shared else (bpy.types.WindowManager, NOTHING)
        return Member(root=owner[0], path=(identity.identifier(self.key),), reach=owner[1]), Some(bound)

    # --- [DRAWING]

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Realizes the list with its entry buttons and side column, absent rows while no owner holds the collection."""

        def built(parts: tuple[ResolvedMember[bpy.types.CollectionProperty], Option[ResolvedMember[bpy.types.IntProperty]]]) -> Outcome[RowDraw]:
            collection, selection = parts
            template = FUNCTIONS["template_list"]
            keywords = {key: value for key, value in self.keywords.items() if key in template.parameters}
            if supports_dragging(self.move, collection):
                keywords["sort_lock"] = True
            tip = item_property(self.tip, collection.descriptor.prop.fixed_type, bpy.types.StringProperty)
            return combined(tip, realized(self.side, identity), realized(self.absent, identity)).map(
                lambda tip, side, absent: partial(
                    self.shown,
                    identity,
                    collection,
                    selection,
                    identity.name(bpy.types.UIList, self.key),
                    {**keywords, **tip.map(lambda prop: {"item_dyntip_propname": prop.identifier}).default_value({})},
                    side,
                    absent,
                )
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
        holder: BpyStruct,
        context: bpy.types.Context,
    ) -> None:
        """Draws the list and its controls over the live collection."""

        def shown(listing: At, active: tuple[RnaOwner | None, str]) -> None:
            paths = (
                tuple(path for owner, member in (listing, active) if owner is not None for path in path_from_context(owner, member).to_list())
                if collection.descriptor.prop.is_runtime and self.move.is_none()
                else ()
            )
            occupied = bool(getattr(*listing))
            options = {"rows": 4 if occupied else 1, **keywords} if paths else keywords
            row = layout.row()
            getattr(row, FUNCTIONS["template_list"].identifier)(name, list_instance(*listing), *listing, *active, **options)
            buttons = row.column(align=True)
            match paths:
                case (items, index):
                    entry_buttons(identity, buttons, items, index, self.keywords, occupied=occupied)
                case _:
                    pass
            side(buttons, holder, context)

        match collection.at(holder, context), selection:
            case Nothing(), _:
                absent(layout, holder, context)
            case Some(listing), Some(bound):
                seq.iter(lambda address: shown(listing, address))(bound.at(holder, context).to_list())
            case Some(listing), Nothing():
                shown(listing, (None, ""))

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Attachments the collection and `active` members read."""
        return tuple(held for member in (self.collection, *self.active.to_list()) for held in member.prerequisites)

    def acquisitions(self, identity: Identity, /) -> Outcome[Acquisitions]:
        """Acquires the list class, row menu, drag operator, and selection attachments."""

        def drag_item(_call: Call[Empty]) -> Outcome[Answer]:
            """Drags the active item by list rows, Escape restoring its row."""
            return Ok(Done())

        def built(name: str, collection: ResolvedMember[bpy.types.CollectionProperty], selection: Option[Selection]) -> Acquisitions:
            bridge = (
                (
                    Tier.ATTACHMENTS,
                    pointed(
                        target.root,
                        rna(target.path),
                        replaced_keywords(
                            bpy.props.IntProperty(options={"HIDDEN", "SKIP_SAVE"}), Callbacks(get=partial(selected_index, collection, bound), set=partial(write_selected, collection, bound))
                        ),
                    ),
                )
                for target, pointer in selection.to_list()
                for bound in pointer.to_list()
            )
            dragging = supports_dragging(self.move, collection)
            active_prop = selection.starmap(lambda target, _: str(target.path[-1]))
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
                *bridge,
                *((Operator[Empty](form=Empty, run=drag_item, invoke=Some(modal), options=frozenset({"INTERNAL", "UNDO"}), named=Some(self._drag_key)),) if dragging else ()),
                (Tier.INTERFACE, Classes(build=partial(self._classes, identity, name, collection, dragging=dragging))),
                *(((Tier.APPENDS, self._menu(identity, name)),) if self.menu else ()),
            )

        return self._resolved(identity).map(lambda parts: built(identity.name(bpy.types.UIList, self.key), *parts))

    def _classes(self, identity: Identity, name: str, collection: ResolvedMember[bpy.types.CollectionProperty], *, dragging: bool) -> Outcome[tuple[builtins.type[bpy.types.UIList], ...]]:
        """Builds the list class once its tier opens and its fields, cells, item members, and drag operator resolve."""
        fixed = collection.descriptor.prop.fixed_type
        label = item_name(collection.descriptor.prop)

        def fielded(attachment: Attachment[G]) -> Outcome[tuple[RowDraw, ...]]:
            return attachment.bound(identity).bind(
                lambda attached: accumulated(
                    Property(target=Member(root=attached.form, path=(member,)), keywords={"text": ""}).drawn(identity).map(lambda draw: partial(draw_grouped, attached, draw))
                    for member in annotated(attached.form)
                )
            )

        cells = combined(self.attachment.map(fielded).default_value(Ok(())), realized(self.cells, identity)).outcome
        icon = item_property(self.icon, fixed, bpy.types.IntProperty)
        drag = Some(identity.name(bpy.types.Operator, self._drag_key)) if dragging else NOTHING

        def classed(parts: tuple[tuple[tuple[RowDraw, ...], RowDraw], Option[bpy.types.IntProperty], Option[bpy.types.Property]]) -> builtins.type[bpy.types.UIList]:
            (fields, drawn), icons, order = parts
            shown = partial(joined_draws, (*fields, drawn))

            def draw_item(
                ui: bpy.types.UIList,
                context: bpy.types.Context,
                layout: bpy.types.UILayout,
                data: BpyStruct,
                item: Item,
                icon: int,
                active_data: BpyStruct | None,
                active_property: str,
                index: int = 0,
                _flt_flag: int = 0,
            ) -> None:
                editable = self.enabled.map(lambda predicate: eval_predicate(predicate, context, ui, item)).default_value(Ok(True))
                match identity.telemetry.settled(editable):
                    case Some(enabled):
                        row = layout.row(align=True)
                        row.enabled = enabled
                        value = icons.map(lambda prop: getattr(item, prop.identifier)).default_value(icon)
                        label.map(lambda named: row.prop(item, named, text="", emboss=False, icon_value=value)).default_with(lambda: row.label(text="", icon_value=value))
                        if ui.layout_type == "DEFAULT":
                            shown(row, item, context)
                            selected = Some((active_data, active_property)) if active_data is not None else region_index(context, name, ui.list_id)
                            if isinstance(drag, Some) and selected.map(read_index).default_value(-1) == index:
                                row.context_pointer_set(name, data)
                                seq.iter(lambda owner: row.context_pointer_set(active_key(name), owner))(option.of_optional(active_data).to_list())
                                identity.telemetry.faulted(draw_button(row, FUNCTIONS["operator"], (drag.value, ()), {"text": "", "icon": "GRIP", "emboss": False}, invoked=True))
                    case Nothing():
                        pass

            def filter_items(ui: bpy.types.UIList, context: bpy.types.Context, data: BpyStruct, propname: str) -> tuple[list[int], list[int]]:
                items: bpy.types.bpy_prop_collection[Item] = getattr(data, propname)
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

                if not ui.use_filter_sort_lock:
                    sorts = line.row(align=True)
                    sorts.prop(ui, "use_filter_sort_alpha", toggle=True, icon_only=True)
                    sorts.prop(ui, "use_filter_sort_reverse", toggle=True, icon_only=True, icon="SORT_DESC" if ui.use_filter_sort_reverse else "SORT_ASC")

                if isinstance(filters := self.filters, Some):
                    for member in annotated(filters.value):
                        layout.prop(ui, member)

            filtering = {"filter_items": filter_items} if dragging or self.where.is_some() or order.is_some() else {}
            declared = self.filters.map(lambda form: {"__annotations__": annotated(form), "draw_filter": draw_filter}).default_value({})
            return type(name, (bpy.types.UIList,), {"bl_idname": name, "draw_item": draw_item, **filtering, **declared})

        return combined(cells, icon, item_property(self.order, fixed, bpy.types.Property)).outcome.map(lambda parts: (classed(parts),))

    @contextmanager
    def _menu(self, identity: Identity, name: str) -> Generator[Outcome[None]]:
        """Holds the list's row context menu for the registration scope."""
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


def entry_buttons(identity: Identity, column: bpy.types.UILayout, items: str, index: str, keywords: Keywords, /, *, occupied: bool) -> None:
    """Draws stock add, remove, menu, and move buttons beside a bound list."""
    values = {"list_path": items, "active_index_path": index}

    def button(layout: bpy.types.UILayout, operation: OperatorFunction, icon: str, **properties: str) -> None:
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


def draw_list_menu(name: str, draw: RowDraw, menu: UI_MT_list_item_context_menu, context: bpy.types.Context) -> None:
    """Draws the menu rows while the clicked list is the named list."""
    seq.iter(lambda layout: draw(layout, context, context))(
        option.of_optional(getattr(menu, "layout", None)).filter(lambda _: option.of_optional(context.ui_list).filter(lambda ui: ui.bl_idname == name).is_some()).to_list()
    )


def draw_grouped[T: bpy.types.PropertyGroup](attached: Attached[T], draw: RowDraw, layout: bpy.types.UILayout, holder: BpyStruct, context: bpy.types.Context) -> None:
    """Draws over the item's attached group."""
    draw(layout, getattr(holder, attached.name), context)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ItemList"]
