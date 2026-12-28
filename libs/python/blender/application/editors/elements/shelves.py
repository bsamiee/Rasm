"""Native asset shelves and commands that act on the shelf's selected asset."""

from collections.abc import Callable
from functools import partial, wraps
from typing import Literal, TYPE_CHECKING

import bpy
from expression import NOTHING, Ok, Option, option
import msgspec
from rasm.editors.resources.icons import Icon

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Command, Empty, Operator, polled
from rasm.addons.commands.placements import idname, Placement, PopupKind, PopupTarget
from rasm.addons.commands.results import Answer
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.acquisitions import Classes, Tier
from rasm.addons.registration.declarations import acquired_rows, Acquisitions
from rasm.datablocks.operators import OperatorFunction
from rasm.datablocks.rna.conditions import Condition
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
    activate: Command | OperatorFunction | None = None
    drag: bool | Command | OperatorFunction = True
    active: Callable[[bpy.types.Context], bpy.types.AssetWeakReference | None] | None = None
    menu: tuple[RowContent, ...] = ()
    preview: int | None = None
    options: frozenset[Literal["NO_ASSET_DRAG", "DEFAULT_VISIBLE", "STORE_ENABLED_CATALOGS_IN_PREFERENCES", "ACTIVATE_FOR_CONTEXT_MENU"]] = frozenset({"STORE_ENABLED_CATALOGS_IN_PREFERENCES"})
    condition: Option[Condition] = NOTHING

    @property
    def target(self) -> PopupTarget:
        """Native identity shared by the editor shelf and its popover."""
        return PopupTarget(self.key, PopupKind.SHELF)

    @property
    def popup(self) -> Placement:
        """Open the shelf at the pointer through the window manager."""
        return Placement(self.target)

    def popover(self, *, name: str = "", icon: Option[Icon] = NOTHING) -> Opens:
        """Draw Blender's asset shelf opener with an optional label and icon."""
        return Opens(target=self.target, keywords={"name": name}, icon=icon)

    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Acquire click and drag commands and context rows before registering the shelf."""
        actions = {member: action for member, action in (("bl_activate_operator", self.activate), ("bl_drag_operator", self.drag)) if action is not None and not isinstance(action, bool)}

        assets = self.assets

        def asset_poll(_cls: type[bpy.types.AssetShelf], asset: bpy.types.AssetRepresentation | None) -> bool:
            return asset is not None and (assets is None or assets(asset))

        def classed(menu: RowDraw | None) -> tuple[type, ...]:
            name = idname(identity, self.target)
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
                        **{member: idname(identity, action) for member, action in actions.items()},
                        **polled(self.condition),
                        **({"asset_poll": classmethod(asset_poll)} if self.assets is not None else {}),
                        **({"get_active_asset": classmethod(active_asset)} if active is not None else {}),
                        **({"draw_context_menu": classmethod(context_menu)} if menu is not None else {}),
                        **({"bl_default_preview_size": self.preview} if self.preview is not None else {}),
                    },
                ),
            )

        return (*acquired_rows((*actions.values(), *self.menu)), (Tier.INTERFACE, Classes(build=lambda: realized(self.menu, identity).map(classed) if self.menu else Ok(classed(None)))))


# --- [OPERATIONS] -----------------------------------------------------------------------


def asset_action(use: Callable[[Call[Empty], bpy.types.AssetRepresentation], Outcome[Answer]], /) -> Operator[Empty]:
    """Make an undoable click or drag action over Blender's current asset."""

    @Operator.of(Empty, options=frozenset({"INTERNAL", "UNDO"}))
    @wraps(use)
    def acted(call: Call[Empty]) -> Outcome[Answer]:
        return option.of_optional(getattr(call.context, "asset", None)).to_result_with(partial(Fault.of, Reason.ABSENT, "bpy.context", member="asset")).bind(partial(use, call))

    return acted


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Shelf", "asset_action"]
