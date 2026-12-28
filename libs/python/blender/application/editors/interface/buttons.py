"""Draw buttons that run operators, open menus, panels and asset shelves, and show shortcuts."""

from collections.abc import Generator
from contextlib import contextmanager
from functools import partial
from typing import Final, Literal, Protocol, runtime_checkable, TYPE_CHECKING, TypeIs

import bpy
from expression import Ok, option
from expression.collections import seq

from rasm.addons.addon import Addon
from rasm.addons.keymaps import Keymap
from rasm.addons.operators.calls import OperatorCall, PopupKind, PopupTarget
from rasm.addons.operators.operator import Draw, Operator, OperatorType
from rasm.addons.registration.declarations import Declarations, declared_by
from rasm.datablocks.operators import OperatorFunction
from rasm.datablocks.rna.structs import BpyStruct, rna_definition
from rasm.editors.icons import Icon, icon_declarations
from rasm.editors.interface.items import LayoutIcon
from rasm.editors.interface.panels import Panel, Popover
from rasm.editors.interface.properties import label_keywords
from rasm.records.faults import Outcome

if TYPE_CHECKING:
    import _bpy_types
    from bpy.stub_internal import rna_enums

    type StockPopup = type[bpy.types.Menu | bpy.types.Panel | bpy.types.AssetShelf | _bpy_types.Menu | _bpy_types.Panel]

# --- [TYPES] ----------------------------------------------------------------------------


@runtime_checkable
class Popup(Protocol):
    """Declared menu, panel or asset shelf."""

    @property
    def target(self) -> PopupTarget:
        """Name and kind Blender opens it by."""
        ...

    def declarations(self, addon: Addon, /) -> Declarations | Outcome[Declarations]:
        """Registers its class and what it reaches."""
        ...


class Button:
    """Button that runs an operator, or opens a menu, panel or asset shelf, registering what it names.

    `enum` draws a button for each item of an operator's enum, or a menu of them without `expand`. `hold` opens another menu while the button stays pressed.
    """

    __slots__ = ("depress", "direction", "emboss", "enum", "expand", "hold", "icon", "icon_only", "invoke", "label", "search_weight", "target")

    def __init__(
        self,
        target: "OperatorType | OperatorFunction | OperatorCall | Popup | PopupTarget | StockPopup",
        /,
        *,
        text: str | None = None,
        text_ctxt: str = "",
        translate: bool = True,
        icon: Icon | None = None,
        icon_only: bool = False,
        emboss: bool = True,
        depress: bool = False,
        enum: str | None = None,
        expand: bool = True,
        hold: "Popup | PopupTarget | StockPopup | None" = None,
        invoke: bool | None = None,
        direction: Literal["VERTICAL", "HORIZONTAL"] = "VERTICAL",
        search_weight: float = 0.0,
    ) -> None:
        """State what the button does and how it looks. `invoke` overrides whether an operator opens its form first."""
        self.target: Final = target
        self.label: Final = label_keywords(text, text_ctxt, translate=translate)
        self.icon: Final = icon
        self.icon_only: Final = icon_only
        self.emboss: Final = emboss
        self.depress: Final = depress
        self.enum: Final = enum
        self.expand: Final = expand
        self.hold: Final = hold
        self.invoke: Final = invoke
        self.direction: Final = direction
        self.search_weight: Final = search_weight

    # --- [REGISTRATION]

    def declarations(self, _addon: Addon, /) -> Declarations:
        """Acquires the packaged icon and the command, menu, panel or shelf the button names, a panel placed nowhere as a popover."""

        def named(held: object) -> object:
            match held:
                case OperatorCall(operator=operator):
                    return operator
                case Panel(at=()) as panel:
                    return panel.placed(Popover())
                case _:
                    return held

        return (*icon_declarations(option.of_optional(self.icon)), *declared_by(map(named, (self.target, self.hold))))

    # --- [DRAWING]

    def drawn(self, addon: Addon, /) -> Outcome[Draw[BpyStruct]]:
        """Resolves the button's name, values and icon once."""
        return LayoutIcon.of(addon, self._symbol).map(partial(self._draw, addon))

    def draw(self, layout: bpy.types.UILayout, context: bpy.types.Context, addon: Addon, /) -> None:
        """Draws a button made during this redraw, logging a refusal."""
        symbol = self._symbol
        icon: Outcome[LayoutIcon] = Ok(LayoutIcon(symbol)) if symbol is None or isinstance(symbol, str) else LayoutIcon.of(addon, symbol)
        seq.iter(lambda held: self._draw(addon, held)(layout, context, context, addon))(addon.log.to_option(icon).to_list())

    @property
    def _symbol(self) -> Icon | None:
        operator = self.target.operator if isinstance(self.target, OperatorCall) else self.target
        return self.icon if self.icon is not None or not isinstance(operator, OperatorType) else operator.icon

    def _draw(self, addon: Addon, icon: LayoutIcon, /) -> Draw[BpyStruct]:
        popup = popup_of(self.target)
        match self.target:
            case _ if popup is not None and popup.kind is not PopupKind.PIE:
                return partial(self._open, popup.kind, popup.idname(addon), icon)
            case _ if popup is not None:
                return partial(self._run, OperatorCall(popup), icon)
            case PopupTarget() | Popup() | type() as native:
                raise TypeError(native)
            case operator:
                return partial(self._run, OperatorCall.of(operator), icon)

    def _open(self, kind: PopupKind, name: str, icon: LayoutIcon, layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, _addon: Addon) -> None:
        shown = icon.keywords(layout, context, lambda ui: ui.wcol_menu)
        match kind:
            case PopupKind.PANEL:
                layout.popover(name, direction=self.direction, **self.label, **shown)
            case PopupKind.SHELF:
                layout.template_asset_shelf_popover(name, name=self.label.get("text", ""), **shown)
            case _:
                layout.menu(name, **self.label, **shown)

    def _run(self, placement: OperatorCall, icon: LayoutIcon, layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, addon: Addon) -> None:
        operator, target = placement.resolved(addon), placement.operator
        invoked = self.invoke if self.invoke is not None else not isinstance(target, Operator) or target.invoked
        with operator_context(layout, f"{'INVOKE' if invoked else 'EXEC'}_{layout.operator_context.partition('_')[2]}"):
            addon.log.faults(operator.written(self._placed(operator.idname, icon, layout, context, addon)))

    def _placed(self, name: str, icon: LayoutIcon, layout: bpy.types.UILayout, context: bpy.types.Context, addon: Addon, /) -> bpy.types.OperatorProperties | None:
        hold = popup_of(self.hold)
        shown = icon.keywords(
            layout, context, (lambda ui: ui.wcol_toolbar_item) if name == OperatorCall.of(bpy.ops.wm.tool_set_by_id).idname(addon) else (lambda ui: ui.wcol_tool), selected=self.depress
        )
        match self.enum, hold:
            case str(member), _ if self.expand:
                layout.operator_enum(name, member, icon_only=self.icon_only)
                return None
            case str(member), _:
                return layout.operator_menu_enum(name, member, icon=icon.name, **self.label)
            case _, PopupTarget():
                return layout.operator_menu_hold(name, menu=hold.idname(addon), emboss=self.emboss, depress=self.depress, **self.label, **shown)
            case _:
                return layout.operator(name, emboss=self.emboss, depress=self.depress, search_weight=self.search_weight, **self.label, **shown)


class Shortcuts:
    """Key caps of the user's current shortcuts for a keymap the extension adds."""

    __slots__ = ("keymap",)

    def __init__(self, keymap: Keymap, /) -> None:
        """State the keymap."""
        self.keymap: Final = keymap

    def drawn(self, _addon: Addon, /) -> Outcome[Draw[BpyStruct]]:
        """Reads the user's keymap items each redraw."""

        def shown(layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, _addon: Addon) -> None:
            seq.iter(lambda item: layout.template_event_from_keymap_item(item, text=item.name, translate=False))(item for _, item in self.keymap.counterparts(context))

        return Ok(shown)


# --- [OPERATIONS] -----------------------------------------------------------------------


def popup_of(target: object, /) -> PopupTarget | None:
    """Returns what a declared or stock menu, panel or shelf opens as, nothing for an operator."""
    match target:
        case PopupTarget():
            return target
        case type() if issubclass(target, bpy.types.Menu):
            return PopupTarget.menu(target)
        case type() if issubclass(target, bpy.types.Panel):
            return PopupTarget.panel(target)
        case type() if issubclass(target, bpy.types.AssetShelf):
            return PopupTarget.shelf(target)
        case Popup(target=popup):
            return popup
        case _:
            return None


@contextmanager
def operator_context(layout: bpy.types.UILayout, context: str, /) -> Generator[None]:
    """Draws the buttons of the scope under another operator context, the layout's own where Blender has none of that name."""
    prior = layout.operator_context
    if _is_context(context):
        layout.operator_context = context
    try:
        yield
    finally:
        layout.operator_context = prior


def _is_context(name: str, /) -> "TypeIs[rna_enums.OperatorContextItems]":
    prop = rna_definition(bpy.types.UILayout).properties["operator_context"]
    return isinstance(prop, bpy.types.EnumProperty) and name in prop.enum_items_static


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Button", "Shortcuts"]
