"""Declare the tools an extension adds to an editor's toolbar."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from functools import partial
from pathlib import Path
from typing import Literal, TYPE_CHECKING

from bl_ui.space_toolsystem_common import ToolDef
from bl_ui.space_topbar import TOPBAR_PT_tool_settings_extra
import bpy
from expression import Error, Ok, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.drawing.overlays import DrawCallback, Overlay
from rasm.addons.gizmos import GizmoGroup
from rasm.addons.icons import icon_folder
from rasm.addons.keymaps import Bindings, resolved, tool_keymap
from rasm.addons.layout.items import Content, drawing
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.operator import Draw, OperatorType
from rasm.addons.registration.classes import Interface
from rasm.addons.registration.declarations import Declarations, declared_by
from rasm.addons.registration.lifetimes import class_name
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.operators import OperatorFunction
from rasm.datablocks.rna.structs import BpyStruct, rna_definition
from rasm.records.faults import combined, completed, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.names import label

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class Tool[S = None, G = None](msgspec.Struct, frozen=True, kw_only=True):
    """Tool that runs an operator, with its shortcuts, gizmos, cursor drawing and settings in the header.

    `icon` is one of Blender's tool icons or a geometry file among the extension's icons. `settings` replaces every visible property of the operator in the header, `widget_settings` draws over the gizmo group's properties and `extra_settings` in a popover beside them.
    """

    key: Identifier
    operator: OperatorType | OperatorFunction
    icon: str | Path
    bindings: Bindings = ()
    description: str | Callable[[bpy.types.Context, ToolDef, bpy.types.KeyMap | None], str] | None = None
    cursor: "rna_enums.WindowCursorItems | None" = None
    draw_cursor: Overlay[S] | None = None
    widget: str | GizmoGroup[G] | type[bpy.types.GizmoGroup] | None = None
    widget_properties: tuple[tuple[str, object], ...] = ()
    options: frozenset[Literal["KEYMAP_FALLBACK", "USE_BRUSHES"]] = frozenset()
    brush_type: str | None = None
    data_block: str | None = None
    settings: tuple[Content, ...] = ()
    widget_settings: tuple[Content, ...] = ()
    extra_settings: tuple[Content, ...] = ()

    @property
    def pending_cursor(self) -> "rna_enums.WindowCursorItems | None":
        """Cursor of an operator that waits for a location."""
        return self.operator.cursor_pending if isinstance(self.operator, OperatorType) else None

    def widget_name(self, addon: Addon, /) -> str | None:
        """Returns the class name of the tool's gizmo group."""
        match self.widget:
            case GizmoGroup(key=key):
                return addon.name(bpy.types.GizmoGroup, key)
            case type() as stock:
                return class_name(stock)
            case named:
                return named

    def icon_path(self, addon: Addon, /) -> Outcome[str]:
        """Returns the name the toolbar loads the icon by, refusing a file the extension lacks."""
        if isinstance(self.icon, str):
            return Ok(self.icon)
        file = icon_folder(addon) / self.icon
        return Ok(str(file.with_suffix(""))) if file.suffix == ".dat" and file.is_file() else Error(Fault.of(Reason.ABSENT, icon_folder(addon), member=self.icon))


class Toolbar[S = None, G = None](msgspec.Struct, frozen=True, kw_only=True):
    """Tools of one editor and mode, placed after a tool `after` names or at the end, in their order."""

    space: "rna_enums.SpaceTypeItems"
    tools: tuple[Tool[S, G], *tuple[Tool[S, G], ...]]
    mode: str | None = None
    after: frozenset[str] = frozenset()
    separator: bool = False
    group: bool = False

    def activation(self, addon: Addon, tool: Tool[S, G], *, cycle: bool = False, as_fallback: bool = False, while_held: bool = False) -> OperatorCall:
        """Selects a tool, or uses it only while its shortcut is held."""
        target = {"name": addon.name(bpy.types.Operator, tool.key), "space_type": self.space}
        return OperatorCall(bpy.ops.wm.tool_set_by_id_hold, target) if while_held else OperatorCall(bpy.ops.wm.tool_set_by_id, {**target, "cycle": cycle, "as_fallback": as_fallback})

    def declarations(self, addon: Addon, /) -> Declarations:
        """Acquires what each tool reaches, then registers the tools."""
        cursors = tuple(((), None) if tool.draw_cursor is None else tool.draw_cursor.acquired(addon) for tool in self.tools)
        reached = (item for tool in self.tools for item in (tool.widget, tool.operator, *(placement for _, placement in tool.bindings), *tool.settings, *tool.widget_settings, *tool.extra_settings))
        return (*(row for rows, _ in cursors for row in rows), *declared_by(reached), Interface(lambda: self._registered(addon, tuple(callback for _, callback in cursors))))

    @contextmanager
    def _registered(self, addon: Addon, cursors: tuple[DrawCallback | None, ...], /) -> Generator[Outcome[None]]:
        names = tuple(addon.name(bpy.types.Operator, tool.key) for tool in self.tools)
        with ExitStack() as stack:

            def placed(entry: tuple[Tool[S, G], DrawCallback | None, str, str | None]) -> Outcome[None]:
                tool, cursor, name, previous = entry
                first = previous is None

                def installed(cls: type[bpy.types.WorkSpaceTool]) -> Outcome[None]:
                    return (
                        catch(bpy.utils.register_tool, exception=Exception)(
                            cls, after={previous} if previous is not None else set(self.after) or None, separator=self.separator and first, group=self.group and first
                        )
                        .map(lambda _: stack.callback(bpy.utils.unregister_tool, cls))
                        .map(lambda _: None)
                        .map_error(partial(Fault.of, BlenderReason.UNREGISTERED, cls))
                    )

                keymap = " ".join((self.space, *(() if self.mode is None else (self.mode,)), name))
                return (
                    resolved(addon, tool.bindings)
                    .bind(lambda rows: stack.enter_context(tool_keymap(keymap, self.space, rows)))
                    .bind(lambda registered: self._tool_class(addon, tool, cursor, name, registered))
                    .bind(installed)
                )

            yield completed(map(placed, zip(self.tools, cursors, names, (None, *names[:-1]), strict=True))).map(lambda _: None)

    def _tool_class(self, addon: Addon, tool: Tool[S, G], cursor: DrawCallback | None, name: str, keymap: str | None, /) -> Outcome[type[bpy.types.WorkSpaceTool]]:
        def classed(icon: str, settings: Draw[BpyStruct], widget: Draw[BpyStruct], more: Draw[BpyStruct]) -> type[bpy.types.WorkSpaceTool]:
            operator = OperatorCall.of(tool.operator).idname(addon)

            def draw_settings(context: bpy.types.Context, layout: bpy.types.UILayout, active: bpy.types.WorkSpaceTool, *, extra: bool = False) -> None:
                properties = active.operator_properties(operator)
                if extra:
                    more(layout, context, properties, addon)
                    return
                settings(layout, context, properties, addon)
                if tool.widget_settings and active.widget:
                    widget(layout, context, active.gizmo_group_properties(active.widget), addon)
                if tool.extra_settings:
                    layout.popover(TOPBAR_PT_tool_settings_extra.bl_idname, text="...")

            members = {
                "bl_space_type": self.space,
                "bl_context_mode": self.mode,
                "bl_idname": name,
                "bl_label": label(tool.key),
                "bl_description": tool.description,
                "bl_icon": icon,
                "bl_cursor": tool.cursor or tool.pending_cursor,
                "bl_widget": tool.widget_name(addon),
                "bl_widget_properties": list(tool.widget_properties),
                "bl_options": set(tool.options),
                "bl_brush_type": tool.brush_type,
                "bl_data_block": tool.data_block,
                "bl_keymap": keymap,
                "bl_operator": operator,
                "draw_settings": draw_settings,
                "draw_cursor": None if cursor is None else lambda _context, _tool, xy: cursor(Some(xy)),
            }
            return type(name, (bpy.types.WorkSpaceTool,), members)

        return combined(tool.icon_path(addon), drawing(addon, tool.settings or (_every,)), drawing(addon, tool.widget_settings), drawing(addon, tool.extra_settings)).map(classed)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _every(layout: bpy.types.UILayout, _context: bpy.types.Context, data: BpyStruct, _addon: Addon) -> None:
    seq.iter(partial(layout.prop, data))(prop.identifier for prop in rna_definition(data).properties if not prop.is_hidden)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Tool", "Toolbar"]
