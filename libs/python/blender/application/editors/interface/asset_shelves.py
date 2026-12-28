"""Declare asset shelves and the operators that act on their assets."""

from collections.abc import Callable
from functools import partial, wraps
from typing import Literal, TYPE_CHECKING

import bpy
from expression import option

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Command, Draw, Empty, Operator, polled
from rasm.addons.commands.placements import idname, Placement, PopupKind, PopupTarget
from rasm.addons.commands.results import Answer
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.acquisitions import Classes, Tier
from rasm.addons.registration.declarations import acquired_rows, Acquisitions
from rasm.datablocks.operators import OperatorFunction
from rasm.datablocks.rna.conditions import Condition
from rasm.datablocks.rna.structs import BpyStruct
from rasm.editors.interface.items import Content, drawing, Keyed
from rasm.records.faults import Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class AssetShelf(Keyed, frozen=True, kw_only=True):
    """Shelf of assets in an editor, or in a popover while no editor is stated.

    `filters` names the types of data-block shown, and `assets` tests each asset. `activate` runs on a click and `drag` on a drag, `False` refusing one.
    `active` names the asset drawn as active and `menu` draws over an asset's right-click menu.
    """

    space: "rna_enums.SpaceTypeItems" = "TOPBAR"
    filters: tuple[bpy.types.Property, ...] = ()
    assets: Callable[[bpy.types.AssetRepresentation], bool] | None = None
    activate: Command | OperatorFunction | None = None
    drag: Command | OperatorFunction | bool = True
    active: Callable[[Identity, bpy.types.Context], bpy.types.AssetWeakReference | None] | None = None
    menu: tuple[Content, ...] = ()
    preview_size: int | None = None
    options: frozenset[Literal["NO_ASSET_DRAG", "DEFAULT_VISIBLE", "STORE_ENABLED_CATALOGS_IN_PREFERENCES", "ACTIVATE_FOR_CONTEXT_MENU"]] = frozenset({"STORE_ENABLED_CATALOGS_IN_PREFERENCES"})
    condition: Condition | None = None

    @property
    def target(self) -> PopupTarget:
        """Shelf as buttons and shortcuts open it."""
        return PopupTarget(self.key, PopupKind.SHELF)

    @property
    def popup(self) -> Placement:
        """Opens the shelf at the pointer from a shortcut."""
        return Placement(self.target)

    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Acquires the click and drag operators and what the menu reaches, then the shelf class."""
        return (*acquired_rows((self.activate, self.drag, *self.menu)), (Tier.INTERFACE, Classes(build=lambda: drawing(identity, self.menu).map(partial(self._class, identity)))))

    def _class(self, identity: Identity, menu: Draw[BpyStruct], /) -> tuple[type[bpy.types.AssetShelf]]:
        name, assets, active = idname(identity, self.target), self.assets, self.active

        def asset_poll(_cls: type[bpy.types.AssetShelf], asset: bpy.types.AssetRepresentation | None) -> bool:
            return asset is not None and (assets is None or assets(asset))

        def active_asset(_cls: type[bpy.types.AssetShelf]) -> bpy.types.AssetWeakReference | None:
            return None if active is None else active(identity, bpy.context)

        def context_menu(_cls: type[bpy.types.AssetShelf], context: bpy.types.Context, asset: bpy.types.AssetRepresentation, layout: bpy.types.UILayout) -> None:
            menu(layout, context, asset, identity)

        members = {
            "bl_idname": name,
            "bl_space_type": self.space,
            "bl_options": {*self.options, *(("NO_ASSET_DRAG",) if self.drag is False else ())},
            **dict.fromkeys((prop.identifier for prop in self.filters), True),
            **({} if self.activate is None else {"bl_activate_operator": idname(identity, self.activate)}),
            **({} if isinstance(self.drag, bool) else {"bl_drag_operator": idname(identity, self.drag)}),
            **({} if assets is None else {"asset_poll": classmethod(asset_poll)}),
            **({} if active is None else {"get_active_asset": classmethod(active_asset)}),
            **({"draw_context_menu": classmethod(context_menu)} if self.menu else {}),
            **({} if self.preview_size is None else {"bl_default_preview_size": self.preview_size}),
            **polled(option.of_optional(self.condition)),
        }
        return (type(name, (bpy.types.AssetShelf,), members),)


# --- [OPERATIONS] -----------------------------------------------------------------------


def asset_operator(use: Callable[[Call[Empty], bpy.types.AssetRepresentation], Outcome[Answer]], /) -> Operator[Empty]:
    """Makes an operator over the asset clicked or dragged, named and described by the function."""

    @Operator.of(Empty, options=frozenset({"INTERNAL", "UNDO"}))
    @wraps(use)
    def used(call: Call[Empty]) -> Outcome[Answer]:
        asset: bpy.types.AssetRepresentation | None = getattr(call.context, "asset", None)
        return option.of_optional(asset).to_result_with(partial(Fault.of, Reason.ABSENT, "bpy.context", member="asset")).bind(partial(use, call))

    return used


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AssetShelf", "asset_operator"]
