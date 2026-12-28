"""Shelves of assets in an editor or a popover."""

from collections.abc import Callable
from typing import Literal, override, TYPE_CHECKING

import bpy
from expression import Ok

from rasm.addons.addon import Addon
from rasm.addons.layout.items import Content, drawing
from rasm.addons.operators.calls import OperatorCall, PopupClass, PopupTarget
from rasm.addons.operators.operator import OperatorType
from rasm.addons.registration.classes import Interface, native_class
from rasm.addons.registration.declarations import Declarations, declared_by
from rasm.datablocks.operators import OperatorFunction
from rasm.datablocks.rna.conditions import Condition

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class AssetShelf(PopupClass, frozen=True, kw_only=True):
    """Shelf of assets in an editor, or in a popover while no editor is stated.

    `filters` names the types of data-block shown, and `assets` tests each asset. `activate` runs on a click and `drag` on a drag, `False` refusing one, and either finds the asset with `context_member(call.context, bpy.types.AssetRepresentation)`.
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
    def target(self) -> PopupTarget:
        """Opens as a popover."""
        return PopupTarget(bpy.types.AssetShelf, self.key)

    @override
    def declarations(self, addon: Addon, /) -> Declarations:
        """Acquires the click and drag operators and what the menu reaches, then the shelf class."""
        return (*declared_by((self.activate, self.drag, *self.menu)), Interface(lambda: Ok((self._class(addon),))))

    def _class(self, addon: Addon, /) -> type[bpy.types.AssetShelf]:
        assets, active, menu = self.assets, self.active, drawing(addon, self.menu)

        def asset_poll(_cls: type[bpy.types.AssetShelf], asset: bpy.types.AssetRepresentation | None) -> bool:
            return asset is not None and (assets is None or assets(asset))

        def active_asset(_cls: type[bpy.types.AssetShelf]) -> bpy.types.AssetWeakReference | None:
            return None if active is None else active(addon, bpy.context)

        def context_menu(_cls: type[bpy.types.AssetShelf], context: bpy.types.Context, asset: bpy.types.AssetRepresentation, layout: bpy.types.UILayout) -> None:
            menu(layout, context, asset, addon)

        return native_class(
            bpy.types.AssetShelf,
            self.target.idname(addon),
            condition=self.condition,
            bl_space_type=self.space,
            bl_options={*self.options, *(("NO_ASSET_DRAG",) if self.drag is False else ())},
            bl_activate_operator=None if self.activate is None else OperatorCall.of(self.activate).idname(addon),
            bl_drag_operator=None if isinstance(self.drag, bool) else OperatorCall.of(self.drag).idname(addon),
            bl_default_preview_size=self.preview_size,
            asset_poll=None if assets is None else classmethod(asset_poll),
            get_active_asset=None if active is None else classmethod(active_asset),
            draw_context_menu=classmethod(context_menu) if self.menu else None,
            **dict.fromkeys((prop.identifier for prop in self.filters), True),
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AssetShelf"]
