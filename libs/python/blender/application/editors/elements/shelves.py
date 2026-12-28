"""Native asset shelves and commands that act on the shelf's selected asset."""

from collections.abc import Callable
from functools import partial, wraps
from typing import Literal, TYPE_CHECKING

import bpy
from expression import NOTHING, Ok, Option, option
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.operators.calls import OperatorCall, PopupTarget
from rasm.addons.operators.operator import Call, Operator, OperatorType, polled
from rasm.addons.operators.results import OperatorResult
from rasm.addons.registration.classes import Interface
from rasm.addons.registration.declarations import Declarations, declared_by
from rasm.datablocks.operators import OperatorFunction
from rasm.datablocks.rna.conditions import Condition
from rasm.editors.icons import Icon
from rasm.editors.layout.buttons import Opens
from rasm.editors.layout.rows import realized, RowContent, RowDraw
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Identifier

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class Shelf(msgspec.Struct, frozen=True, kw_only=True):
    """Asset shelf with editor placement, native catalog state, and click and drag actions."""

    key: Identifier
    space: "rna_enums.SpaceTypeItems" = "TOPBAR"
    filters: tuple[bpy.types.Property, ...] = ()
    assets: Callable[[bpy.types.AssetRepresentation], bool] | None = None
    activate: OperatorType | OperatorFunction | None = None
    drag: bool | OperatorType | OperatorFunction = True
    active: Callable[[bpy.types.Context], bpy.types.AssetWeakReference | None] | None = None
    menu: tuple[RowContent, ...] = ()
    preview: int | None = None
    options: frozenset[Literal["NO_ASSET_DRAG", "DEFAULT_VISIBLE", "STORE_ENABLED_CATALOGS_IN_PREFERENCES", "ACTIVATE_FOR_CONTEXT_MENU"]] = frozenset({"STORE_ENABLED_CATALOGS_IN_PREFERENCES"})
    condition: Option[Condition] = NOTHING

    @property
    def target(self) -> PopupTarget:
        """Native identity shared by the editor shelf and its popover."""
        return PopupTarget.shelf(self.key)

    @property
    def popup(self) -> OperatorCall:
        """Open the shelf at the pointer through the window manager."""
        return OperatorCall(self.target)

    def popover(self, *, name: str = "", icon: Option[Icon] = NOTHING) -> Opens:
        """Draw Blender's asset shelf opener with an optional label and icon."""
        return Opens(target=self.target, keywords={"name": name}, icon=icon)

    def declarations(self, addon: Addon, /) -> Declarations:
        """Acquire click and drag commands and context rows before registering the shelf."""
        actions = {member: action for member, action in (("bl_activate_operator", self.activate), ("bl_drag_operator", self.drag)) if action is not None and not isinstance(action, bool)}

        assets = self.assets

        def asset_poll(_cls: type[bpy.types.AssetShelf], asset: bpy.types.AssetRepresentation | None) -> bool:
            return asset is not None and (assets is None or assets(asset))

        def classed(menu: RowDraw | None) -> tuple[type, ...]:
            name = self.target.idname(addon)
            active = self.active

            def active_asset(_cls: type[bpy.types.AssetShelf]) -> bpy.types.AssetWeakReference | None:
                return active(bpy.context) if active is not None else None

            def context_menu(_cls: type[bpy.types.AssetShelf], context: bpy.types.Context, asset: bpy.types.AssetRepresentation, layout: bpy.types.UILayout) -> None:
                if menu is not None:
                    menu(layout, asset, context)

            return (
                type(
                    name,
                    (bpy.types.AssetShelf,),
                    {
                        "bl_idname": name,
                        "bl_space_type": self.space,
                        "bl_options": {*self.options, "NO_ASSET_DRAG"} if self.drag is False else set(self.options),
                        **dict.fromkeys((prop.identifier for prop in self.filters), True),
                        **{member: OperatorCall.of(action).idname(addon) for member, action in actions.items()},
                        **polled(self.condition),
                        **({"asset_poll": classmethod(asset_poll)} if self.assets is not None else {}),
                        **({"get_active_asset": classmethod(active_asset)} if active is not None else {}),
                        **({"draw_context_menu": classmethod(context_menu)} if menu is not None else {}),
                        **({"bl_default_preview_size": self.preview} if self.preview is not None else {}),
                    },
                ),
            )

        return (*declared_by((*actions.values(), *self.menu)), Interface(lambda: realized(self.menu, addon).map(classed) if self.menu else Ok(classed(None))))


# --- [OPERATIONS] -----------------------------------------------------------------------


def asset_action(use: Callable[[Call, bpy.types.AssetRepresentation], Outcome[OperatorResult]], /) -> Operator:
    """Make an undoable click or drag action over Blender's current asset."""

    @Operator.of(options=frozenset({"INTERNAL", "UNDO"}))
    @wraps(use)
    def acted(call: Call) -> Outcome[OperatorResult]:
        return option.of_optional(getattr(call.context, "asset", None)).to_result_with(partial(Fault.of, Reason.ABSENT, "bpy.context", member="asset")).bind(partial(use, call))

    return acted


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Shelf", "asset_action"]
