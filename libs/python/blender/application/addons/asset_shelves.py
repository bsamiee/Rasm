"""Declare asset shelves and the operators that act on their assets."""

from collections.abc import Callable
from functools import partial, wraps
from typing import Literal, override, TYPE_CHECKING

import bpy
from expression import Ok, option

from rasm.addons.addon import Addon
from rasm.addons.layout.items import Content, drawing
from rasm.addons.operators.calls import OperatorCall, PopupClass, PopupKind
from rasm.addons.operators.operator import Call, Operator, OperatorType, polled
from rasm.addons.operators.results import OperatorResult
from rasm.addons.registration.classes import Interface
from rasm.addons.registration.declarations import Declarations, declared_by
from rasm.datablocks.operators import OperatorFunction
from rasm.datablocks.rna.conditions import Condition
from rasm.records.faults import Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class AssetShelf(PopupClass, frozen=True, kw_only=True):
    """Shelf of assets in an editor, or in a popover while no editor is stated.

    `filters` names the types of data-block shown, and `assets` tests each asset. `activate` runs on a click and `drag` on a drag, `False` refusing one.
    `active` names the asset drawn as active and `menu` draws over an asset's right-click menu.
    """

    space: "rna_enums.SpaceTypeItems" = "TOPBAR"
    filters: tuple[bpy.types.Property, ...] = ()
    assets: Callable[[bpy.types.AssetRepresentation], bool] | None = None
    activate: OperatorType | OperatorFunction | None = None
    drag: OperatorType | OperatorFunction | bool = True
    active: Callable[[Addon, bpy.types.Context], bpy.types.AssetWeakReference | None] | None = None
    menu: tuple[Content, ...] = ()
    preview_size: int | None = None
    options: frozenset[Literal["NO_ASSET_DRAG", "DEFAULT_VISIBLE", "STORE_ENABLED_CATALOGS_IN_PREFERENCES", "ACTIVATE_FOR_CONTEXT_MENU"]] = frozenset({"STORE_ENABLED_CATALOGS_IN_PREFERENCES"})
    condition: Condition | None = None

    @property
    @override
    def kind(self) -> PopupKind:
        """Opens as a popover."""
        return PopupKind.SHELF

    @override
    def declarations(self, addon: Addon, /) -> Declarations:
        """Acquires the click and drag operators and what the menu reaches, then the shelf class."""
        return (*declared_by((self.activate, self.drag, *self.menu)), Interface(lambda: Ok((self._class(addon),))))

    def _class(self, addon: Addon, /) -> type[bpy.types.AssetShelf]:
        name, assets, active, menu = self.target.idname(addon), self.assets, self.active, drawing(addon, self.menu)

        def asset_poll(_cls: type[bpy.types.AssetShelf], asset: bpy.types.AssetRepresentation | None) -> bool:
            return asset is not None and (assets is None or assets(asset))

        def active_asset(_cls: type[bpy.types.AssetShelf]) -> bpy.types.AssetWeakReference | None:
            return None if active is None else active(addon, bpy.context)

        def context_menu(_cls: type[bpy.types.AssetShelf], context: bpy.types.Context, asset: bpy.types.AssetRepresentation, layout: bpy.types.UILayout) -> None:
            menu(layout, context, asset, addon)

        members = {
            "bl_idname": name,
            "bl_space_type": self.space,
            "bl_options": {*self.options, *(("NO_ASSET_DRAG",) if self.drag is False else ())},
            **dict.fromkeys((prop.identifier for prop in self.filters), True),
            **({} if self.activate is None else {"bl_activate_operator": OperatorCall.of(self.activate).idname(addon)}),
            **({} if isinstance(self.drag, bool) else {"bl_drag_operator": OperatorCall.of(self.drag).idname(addon)}),
            **({} if assets is None else {"asset_poll": classmethod(asset_poll)}),
            **({} if active is None else {"get_active_asset": classmethod(active_asset)}),
            **({"draw_context_menu": classmethod(context_menu)} if self.menu else {}),
            **({} if self.preview_size is None else {"bl_default_preview_size": self.preview_size}),
            **polled(self.condition),
        }
        return type(name, (bpy.types.AssetShelf,), members)


# --- [OPERATIONS] -----------------------------------------------------------------------


def asset_operator(use: Callable[[Call, bpy.types.AssetRepresentation], Outcome[OperatorResult]], /) -> Operator:
    """Makes an operator over the asset clicked or dragged, named and described by the function."""

    @Operator.of(options=frozenset({"INTERNAL", "UNDO"}))
    @wraps(use)
    def used(call: Call) -> Outcome[OperatorResult]:
        asset: bpy.types.AssetRepresentation | None = getattr(call.context, "asset", None)
        return option.of_optional(asset).to_result_with(partial(Fault.of, Reason.ABSENT, "bpy.context", member="asset")).bind(partial(use, call))

    return used


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AssetShelf", "asset_operator"]
