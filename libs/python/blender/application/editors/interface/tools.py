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

from rasm.addons.commands.operators import Command, Draw, Operator, Pick
from rasm.addons.commands.placements import idname, Placement
from rasm.addons.input.keymaps import Bindings, resolved, tool_keymap
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.acquisitions import each, Tier
from rasm.addons.registration.declarations import acquired_rows, Acquisitions
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.operators import OperatorFunction
from rasm.datablocks.rna.structs import BpyStruct, rna_definition
from rasm.editors.drawing.overlays import DrawCallback, Overlay
from rasm.editors.icons import icon_folder
from rasm.editors.interface.gizmos import GizmoGroup
from rasm.editors.interface.items import Content, drawing
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.names import label

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class Tool[S = None](msgspec.Struct, frozen=True, kw_only=True):
    """Tool that runs an operator, with its shortcuts, gizmos, cursor drawing and settings in the header.

    `icon` is one of Blender's tool icons or a geometry file among the extension's icons. `settings` replaces every visible property of the operator in the header, `widget_settings` draws over the gizmo group's properties and `extra_settings` in a popover beside them.
    """

    key: Identifier
    operator: Command | OperatorFunction
    icon: str | Path
    bindings: Bindings = ()
    description: str | Callable[[bpy.types.Context, ToolDef, bpy.types.KeyMap | None], str] | None = None
    cursor: "rna_enums.WindowCursorItems | None" = None
    draw_cursor: Overlay[S] | None = None
    widget: str | GizmoGroup | type[bpy.types.GizmoGroup] | None = None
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
        match self.operator:
            case Operator(invoke=Some(Pick(cursor=picked))):
                return picked
            case Command() as command:
                return command.cursor_pending.to_optional()
            case _:
                return None

    def widget_name(self, identity: Identity, /) -> str | None:
        """Returns the class name of the tool's gizmo group."""
        match self.widget:
            case GizmoGroup(key=key):
                return identity.name(bpy.types.GizmoGroup, key)
            case type() as stock:
                return rna_definition(stock).identifier
            case named:
                return named

    def icon_path(self, identity: Identity, /) -> Outcome[str]:
        """Returns the name the toolbar loads the icon by, refusing a file the extension lacks."""
        if isinstance(self.icon, str):
            return Ok(self.icon)
        file = icon_folder(identity) / self.icon
        return Ok(str(file.with_suffix(""))) if file.suffix == ".dat" and file.is_file() else Error(Fault.of(Reason.ABSENT, icon_folder(identity), member=self.icon))


class Toolbar[S = None](msgspec.Struct, frozen=True, kw_only=True):
    """Tools of one editor and mode, placed after a tool `after` names or at the end, in their order."""

    space: "rna_enums.SpaceTypeItems"
    tools: tuple[Tool[S], *tuple[Tool[S], ...]]
    mode: str | None = None
    after: frozenset[str] = frozenset()
    separator: bool = False
    group: bool = False

    def activation(self, identity: Identity, tool: Tool[S], *, cycle: bool = False, as_fallback: bool = False, while_held: bool = False) -> Placement:
        """Selects a tool, or uses it only while its shortcut is held."""
        target = {"name": identity.name(bpy.types.Operator, tool.key), "space_type": self.space}
        return Placement(bpy.ops.wm.tool_set_by_id_hold, target) if while_held else Placement(bpy.ops.wm.tool_set_by_id, {**target, "cycle": cycle, "as_fallback": as_fallback})

    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Acquires what each tool reaches, then registers the tools."""
        cursors = tuple(((), None) if tool.draw_cursor is None else tool.draw_cursor.acquired(identity) for tool in self.tools)
        reached = (item for tool in self.tools for item in (tool.widget, tool.operator, *(placement for _, placement in tool.bindings), *tool.settings, *tool.widget_settings, *tool.extra_settings))
        return (*(row for rows, _ in cursors for row in rows), *acquired_rows(reached), (Tier.INTERFACE, self._registered(identity, tuple(callback for _, callback in cursors))))

    @contextmanager
    def _registered(self, identity: Identity, cursors: tuple[DrawCallback | None, ...], /) -> Generator[Outcome[None]]:
        names = tuple(identity.name(bpy.types.Operator, tool.key) for tool in self.tools)
        with ExitStack() as stack:

            def placed(entry: tuple[Tool[S], DrawCallback | None, str, str | None]) -> Outcome[None]:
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
                    resolved(identity, tool.bindings)
                    .bind(lambda rows: stack.enter_context(tool_keymap(keymap, self.space, rows)))
                    .bind(lambda registered: self._tool_class(identity, tool, cursor, name, registered))
                    .bind(installed)
                )

            yield each(placed, zip(self.tools, cursors, names, (None, *names[:-1]), strict=True))

    def _tool_class(self, identity: Identity, tool: Tool[S], cursor: DrawCallback | None, name: str, keymap: str | None, /) -> Outcome[type[bpy.types.WorkSpaceTool]]:
        def classed(icon: str, settings: Draw[BpyStruct], widget: Draw[BpyStruct], more: Draw[BpyStruct]) -> type[bpy.types.WorkSpaceTool]:
            operator = idname(identity, tool.operator)

            def draw_settings(context: bpy.types.Context, layout: bpy.types.UILayout, active: bpy.types.WorkSpaceTool, *, extra: bool = False) -> None:
                properties = active.operator_properties(operator)
                if extra:
                    more(layout, context, properties, identity)
                    return
                settings(layout, context, properties, identity)
                if tool.widget_settings and active.widget:
                    widget(layout, context, active.gizmo_group_properties(active.widget), identity)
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
                "bl_widget": tool.widget_name(identity),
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

        return combined(tool.icon_path(identity), drawing(identity, tool.settings or (_every,)), drawing(identity, tool.widget_settings), drawing(identity, tool.extra_settings)).map(classed)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _every(layout: bpy.types.UILayout, _context: bpy.types.Context, data: BpyStruct, _identity: Identity) -> None:
    seq.iter(partial(layout.prop, data))(prop.identifier for prop in rna_definition(data).properties if not prop.is_hidden)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Tool", "Toolbar"]
