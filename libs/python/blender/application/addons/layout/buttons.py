"""Draw buttons that run operators and open menus, panels and asset shelves."""

from collections.abc import Generator
from contextlib import contextmanager
from dataclasses import dataclass, KW_ONLY
from functools import partial
from typing import ClassVar, Final, Literal, TYPE_CHECKING, TypeIs

import bpy
from expression import Ok

from rasm.addons.addon import Addon
from rasm.addons.icons import Icon, icon_declarations, LayoutIcon
from rasm.addons.layout.properties import label_keywords, LabelKeywords
from rasm.addons.operators.calls import OperatorCall, PopupClass, PopupKind, PopupTarget, ResolvedCall
from rasm.addons.operators.jobs import JOBS
from rasm.addons.operators.operator import Call, Draw, Operator, OperatorType
from rasm.addons.registration.declarations import Declarations, declared_by
from rasm.addons.theme import WidgetRole
from rasm.datablocks.operators import operator_idname, OperatorFunction
from rasm.datablocks.rna.structs import BpyStruct
from rasm.records.faults import Outcome

if TYPE_CHECKING:
    import _bpy_types
    from bpy.stub_internal import rna_enums

    type StockPopup = type[bpy.types.Menu | bpy.types.Panel | bpy.types.AssetShelf | _bpy_types.Menu | _bpy_types.Panel]

# --- [VALUES] ---------------------------------------------------------------------------

_CONTEXTS: Final = frozenset(item.identifier for prop in (bpy.types.UILayout.bl_rna.properties["operator_context"],) if isinstance(prop, bpy.types.EnumProperty) for item in prop.enum_items_static)
_TOOL: Final = operator_idname(bpy.ops.wm.tool_set_by_id)

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(frozen=True, slots=True)
class Button:
    """Button that runs an operator, or opens a menu, panel or asset shelf, registering what it names.

    `enum` draws a button for each item of an operator's enum, or a menu of them without `expand`. `hold` opens another menu while the button stays pressed.
    `invoke` overrides whether an operator opens its form first.
    """

    target: "OperatorType | OperatorFunction | OperatorCall | PopupClass | PopupTarget | StockPopup"
    _: KW_ONLY
    text: str | None = None
    text_ctxt: str = ""
    translate: bool = True
    icon: Icon | None = None
    icon_only: bool = False
    emboss: bool = True
    depress: bool = False
    enum: str | None = None
    expand: bool = True
    hold: "PopupClass | PopupTarget | StockPopup | None" = None
    invoke: bool | None = None
    direction: Literal["VERTICAL", "HORIZONTAL"] = "VERTICAL"
    search_weight: float = 0.0

    def declarations(self, _addon: Addon, /) -> Declarations:
        """Acquires the packaged icon and the command, menu, panel or shelf the button names."""
        return (*icon_declarations(self.icon), *declared_by(held.opened if isinstance(held, PopupClass) else held for held in (self.target, self.hold)))

    def drawn(self, addon: Addon, /) -> Outcome[Draw[BpyStruct]]:
        """Resolves the button's name, values and icon once."""
        operator = self.target.operator if isinstance(self.target, OperatorCall) else self.target
        return LayoutIcon.of(addon, operator.icon if self.icon is None and isinstance(operator, OperatorType) else self.icon).map(partial(self._draw, addon))

    def draw(self, layout: bpy.types.UILayout, context: bpy.types.Context, addon: Addon, /) -> None:
        """Draws a button made during this redraw, logging a refusal."""
        for drawn in addon.log.to_option(self.drawn(addon)).to_list():
            drawn(layout, context, context, addon)

    def _draw(self, addon: Addon, icon: LayoutIcon, /) -> Draw[BpyStruct]:
        label = label_keywords(self.text, self.text_ctxt, translate=self.translate)
        popup = PopupTarget.of(self.target)
        match self.target:
            case _ if popup is not None and popup.kind is not PopupKind.PIE:
                return partial(self._open, popup.kind, popup.idname(addon), icon, label)
            case _ if popup is not None:
                return partial(self._run, OperatorCall(popup).resolved(addon), icon, label)
            case type() as stock:
                raise TypeError(stock)
            case operator:
                return partial(self._run, OperatorCall.of(operator).resolved(addon), icon, label)

    def _open(self, kind: PopupKind, name: str, icon: LayoutIcon, label: LabelKeywords, layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, _addon: Addon) -> None:
        shown = icon.keywords(layout, context, lambda ui: ui.wcol_menu)
        match kind:
            case PopupKind.PANEL:
                layout.popover(name, direction=self.direction, **label, **shown)
            case PopupKind.SHELF:
                layout.template_asset_shelf_popover(name, name=self.text or "", **shown)
            case _:
                layout.menu(name, **label, **shown)

    def _run(self, call: ResolvedCall, icon: LayoutIcon, label: LabelKeywords, layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, addon: Addon) -> None:
        operator = self.target.operator if isinstance(self.target, OperatorCall) else self.target
        invoked = self.invoke if self.invoke is not None else not isinstance(operator, Operator) or operator.invoked
        with operator_context(layout, f"{'INVOKE' if invoked else 'EXEC'}_{layout.operator_context.partition('_')[2]}"):
            addon.log.faults(call.written(self._placed(call.idname, icon, label, layout, context, addon)))

    def _placed(self, name: str, icon: LayoutIcon, label: LabelKeywords, layout: bpy.types.UILayout, context: bpy.types.Context, addon: Addon, /) -> bpy.types.OperatorProperties | None:
        role: WidgetRole = (lambda ui: ui.wcol_toolbar_item) if name == _TOOL else (lambda ui: ui.wcol_tool)
        match self.enum, PopupTarget.of(self.hold):
            case str(member), _ if self.expand:
                layout.operator_enum(name, member, icon_only=self.icon_only)
                return None
            case str(member), _:
                return layout.operator_menu_enum(name, member, icon=icon.name, **label)
            case _, PopupTarget() as hold:
                shown = icon.keywords(layout, context, role, selected=self.depress)
                return layout.operator_menu_hold(name, menu=hold.idname(addon), emboss=self.emboss, depress=self.depress, **label, **shown)
            case _:
                shown = icon.keywords(layout, context, role, selected=self.depress)
                return layout.operator(name, emboss=self.emboss, depress=self.depress, search_weight=self.search_weight, **label, **shown)


@Operator.of(icon="CANCEL", options=frozenset({"INTERNAL"}))
def stop_jobs(call: Call) -> None:
    """Stops the operators that run and wait. What they have finished stays."""
    JOBS[call.addon].close()


@dataclass(frozen=True, slots=True)
class JobProgress:
    """Share done of the operator that runs in steps, with the button `stop`, and nothing while none runs."""

    stop: ClassVar[Operator] = stop_jobs

    def declarations(self, _addon: Addon, /) -> Declarations:
        """Registers the jobs and the button."""
        return JOBS, self.stop

    def drawn(self, _addon: Addon, /) -> Outcome[Draw[BpyStruct]]:
        """Reads the running job at each redraw."""
        return Ok(self.draw)

    @staticmethod
    def draw(layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, addon: Addon, /) -> None:
        """Draws the row during a redraw."""
        if (job := JOBS[addon].running) is not None:
            row = layout.row(align=True)
            row.progress(factor=job.share, text=job.title)
            Button(stop_jobs, text="").draw(row, context, addon)


# --- [OPERATIONS] -----------------------------------------------------------------------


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
    return name in _CONTEXTS


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Button", "JobProgress"]
