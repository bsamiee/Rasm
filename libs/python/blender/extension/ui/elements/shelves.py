"""Native asset shelves and commands that act on the shelf's selected asset."""

from collections.abc import Callable
from functools import partial, wraps
from typing import Literal, TYPE_CHECKING

import bpy
from expression import NOTHING, Ok, Option, option
import msgspec

from rasm.records.faults import Fault, Outcome, Reason

from ...commands.native import Operation
from ...commands.operators import Answer, Call, Command, Empty, Operator
from ...commands.placements import idname, Placement, PopupKind, PopupTarget
from ...data.lifecycle.acquisitions import Classes, Tier
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import acquired_rows, Acquisitions
from ...data.rna.conditions import Condition, polled
from ...files.assets import AssetMark
from ..layout.rows import Opens, realized, RowContent, RowDraw
from ..resources.icons import Icon

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [MODELS] ---------------------------------------------------------------------------


class Shelf(msgspec.Struct, frozen=True, kw_only=True):
    """Asset shelf with editor placement, native catalog state, and click and drag actions."""

    key: Key
    space: "rna_enums.SpaceTypeItems" = "TOPBAR"
    filters: tuple[bpy.types.Property, ...] = ()
    assets: frozenset[Key] | Callable[[bpy.types.AssetRepresentation], bool] | None = None
    activate: Command | Operation | None = None
    drag: bool | Command | Operation = True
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

        def built() -> Outcome[tuple[type, ...]]:
            name = idname(identity, self.target)
            accepts, active = self.assets, self.active

            def asset_poll(_cls: type[bpy.types.AssetShelf], asset: bpy.types.AssetRepresentation) -> bool:
                match accepts:
                    case frozenset(keys):
                        return AssetMark.key_of(identity, asset).filter(keys.__contains__).is_some()
                    case Callable():
                        return accepts(asset)
                    case _:
                        return True

            def active_asset(_cls: type[bpy.types.AssetShelf]) -> bpy.types.AssetWeakReference | None:
                return active(bpy.context) if active is not None else None

            def classed(menu: RowDraw | None) -> tuple[type, ...]:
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
                            **({"asset_poll": classmethod(asset_poll)} if accepts is not None else {}),
                            **({"get_active_asset": classmethod(active_asset)} if active is not None else {}),
                            **({"draw_context_menu": classmethod(context_menu)} if menu is not None else {}),
                            **({"bl_default_preview_size": self.preview} if self.preview is not None else {}),
                        },
                    ),
                )

            return realized(self.menu, identity).map(classed) if self.menu else Ok(classed(None))

        return (*acquired_rows((*actions.values(), *self.menu)), (Tier.INTERFACE, Classes(build=built)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def asset_action(use: Callable[[Call[Empty], bpy.types.AssetRepresentation], Outcome[Answer]], /) -> Operator[Empty]:
    """Make an undoable click or drag action over Blender's current asset."""

    @Operator.of(Empty, options=frozenset({"INTERNAL", "UNDO"}))
    @wraps(use)
    def acted(call: Call[Empty]) -> Outcome[Answer]:
        return option.of_optional(getattr(call.context, "asset", None)).to_result_with(partial(Fault.of, Reason.ABSENT, "bpy.context", member="asset")).bind(partial(use, call))

    return acted
