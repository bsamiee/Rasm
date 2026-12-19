"""Native asset shelves with asset prefilters, click and drag actions, and popover placement."""

from collections.abc import Callable
from functools import partial, wraps
from typing import Literal, TYPE_CHECKING

import bpy
from expression import NOTHING, Option, option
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
    """Asset shelf shown in an editor or opened as a popover, with native search and catalog state."""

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
        """Native shelf identity for a popover or keymap."""
        return PopupTarget(self.key, PopupKind.SHELF)

    @property
    def popup(self) -> Placement:
        """Open this shelf at the pointer through the window manager."""
        return Placement(self.target)

    def popover(self, *, name: str = "", icon: Option[Icon] = NOTHING) -> Opens:
        """Draw a native asset shelf opener."""
        return Opens(target=self.target, keywords={"name": name}, icon=icon)

    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Register the click and drag commands before the shelf and release them after it."""
        actions = (*((("bl_activate_operator", self.activate),) if self.activate is not None else ()), *((("bl_drag_operator", self.drag),) if not isinstance(self.drag, bool) else ()))
        return (*acquired_rows((*self.menu, *(action for _, action in actions))), (Tier.INTERFACE, Classes(build=partial(self._classes, identity, actions))))

    def _classes(self, identity: Identity, actions: tuple[tuple[str, Command | Operation], ...]) -> Outcome[tuple[type, ...]]:
        """Bind the native shelf type and draw its right-click rows over the clicked asset."""
        name = identity.name(bpy.types.AssetShelf, self.key)

        def asset_poll(_cls: type[bpy.types.AssetShelf], asset: bpy.types.AssetRepresentation) -> bool:
            match self.assets:
                case frozenset(keys):
                    return AssetMark.key_of(identity, asset).filter(keys.__contains__).is_some()
                case accepts if accepts is not None:
                    return accepts(asset)
                case _:
                    return True

        def get_active_asset(_cls: type[bpy.types.AssetShelf]) -> bpy.types.AssetWeakReference | None:
            return self.active(bpy.context) if self.active is not None else None

        def built(realized_menu: RowDraw) -> tuple[type, ...]:
            def menu_draw(_cls: type[bpy.types.AssetShelf], context: bpy.types.Context, asset: bpy.types.AssetRepresentation, layout: bpy.types.UILayout) -> None:
                realized_menu(layout, asset, context)

            options = self.options | ({"NO_ASSET_DRAG"} if self.drag is False else set())
            return (
                type(
                    name,
                    (bpy.types.AssetShelf,),
                    {
                        "bl_idname": name,
                        "bl_space_type": self.space,
                        "bl_options": set(options),
                        **dict.fromkeys((prop.identifier for prop in self.filters), True),
                        **polled(self.condition),
                        **({"asset_poll": classmethod(asset_poll)} if self.assets is not None else {}),
                        **({"get_active_asset": classmethod(get_active_asset)} if self.active is not None else {}),
                        **({"draw_context_menu": classmethod(menu_draw)} if self.menu else {}),
                        **{member: idname(identity, action) for member, action in actions},
                        **({"bl_default_preview_size": self.preview} if self.preview is not None else {}),
                    },
                ),
            )

        return realized(self.menu, identity).map(built)


# --- [OPERATIONS] -----------------------------------------------------------------------


def asset_action(use: Callable[[Call[Empty], bpy.types.AssetRepresentation], Outcome[Answer]], /) -> Operator[Empty]:
    """Wrap a click or drag callback as an undoable command using the shelf button's asset context."""

    @wraps(use)
    def acted(call: Call[Empty]) -> Outcome[Answer]:
        return option.of_optional(getattr(call.context, "asset", None)).to_result_with(lambda: Fault.of(Reason.ABSENT, "bpy.context", member="asset")).bind(lambda asset: use(call, asset))

    return Operator.of(Empty, options=frozenset({"INTERNAL", "UNDO"}))(acted)


# --- [EXPORTS] --------------------------------------------------------------------------


__all__ = ["Shelf", "asset_action"]
