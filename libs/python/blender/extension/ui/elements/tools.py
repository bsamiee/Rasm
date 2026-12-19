"""Workspace tools an extension registers into a toolbar."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from functools import partial, reduce
from pathlib import Path
from typing import Literal, TYPE_CHECKING

from bl_ui.space_toolsystem_common import ToolDef
from bl_ui.space_topbar import TOPBAR_PT_tool_settings_extra
import bpy
from expression import NOTHING, Ok, Option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.records.faults import combined, Fault, Outcome, paired, Reason
from rasm.records.fields import label

from ...commands.invocations import Pick
from ...commands.keymaps import Bindings, resolved, tool_keymap
from ...commands.native import Operation
from ...commands.operators import Command, Operator
from ...commands.placements import idname, Placement
from ...data.lifecycle.acquisitions import Tier
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import acquired_rows, Acquisitions
from ...data.rna.paths import rna_definition, Struct
from ...errors import HostReason
from ..drawing.handlers import DrawCallback, Drawing
from ..layout.rows import realized, RowContent, RowDraw
from ..resources.icons import Icons
from .gizmos import GizmoGroup

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [MODELS] ---------------------------------------------------------------------------


class Tool[S = None](msgspec.Struct, frozen=True, kw_only=True):
    """Toolbar tool labelled by its key, running an operator, with its icon, key bindings, widget group, cursor drawing, and header settings."""

    key: Key
    operator: Command | Operation
    icon: str | Path
    bindings: Bindings = ()
    description: Option[str | Callable[[bpy.types.Context, ToolDef, bpy.types.KeyMap | None], str]] = NOTHING
    cursor: "Option[rna_enums.WindowCursorItems]" = NOTHING
    widget: Option[GizmoGroup | type[bpy.types.GizmoGroup]] = NOTHING
    widget_properties: tuple[tuple[str, object], ...] = ()
    pointer: Option[Drawing[S]] = NOTHING
    options: frozenset[Literal["KEYMAP_FALLBACK", "USE_BRUSHES"]] = frozenset()
    brush_type: Option[str] = NOTHING
    data_block: Option[str] = NOTHING
    settings: tuple[RowContent, ...] = ()
    widget_settings: tuple[RowContent, ...] = ()
    extra_settings: tuple[RowContent, ...] = ()


class Tools[S = None](msgspec.Struct, frozen=True, kw_only=True):
    """Tools of one toolbar space and context mode, the first after a tool `after` names or at the end, each later tool after its predecessor."""

    # --- [STATE]

    space: "rna_enums.SpaceTypeItems"
    tools: tuple[Tool[S], *tuple[Tool[S], ...]]
    mode: Option[str] = NOTHING
    after: frozenset[str] = frozenset()
    separator: bool = False
    group: bool = False

    # --- [ACTIVATION]

    def activation(self, identity: Identity, tool: Tool[S], *, cycle: bool = False, as_fallback: bool = False, while_held: bool = False) -> Placement:
        """Activates the tool persistently or until the trigger is released."""
        target = {"name": identity.name(bpy.types.Operator, tool.key), "space_type": self.space}
        return Placement(bpy.ops.wm.tool_set_by_id_hold, target) if while_held else Placement(bpy.ops.wm.tool_set_by_id, {**target, "cycle": cycle, "as_fallback": as_fallback})

    # --- [REGISTRATION]

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns what every tool holds, then the toolbar registration."""
        pointers = tuple(tool.pointer.map(lambda drawing: drawing.acquired(identity)) for tool in self.tools)
        held = tuple(
            row
            for tool, pointed in zip(self.tools, pointers)
            for row in (
                *(widget for widget in tool.widget.to_list() if isinstance(widget, GizmoGroup)),
                *(row for rows, _ in pointed.to_list() for row in rows),
                *acquired_rows((tool.operator, *(placement for _, placement in tool.bindings), *tool.settings, *tool.widget_settings, *tool.extra_settings)),
            )
        )
        return (*held, (Tier.INTERFACE, registered(self, identity, tuple(pointed.starmap(lambda _rows, callback: callback) for pointed in pointers))))

    def tool_class(self, identity: Identity, tool: Tool[S], pointer: Option[DrawCallback], keymap: str | None) -> Outcome[type[bpy.types.WorkSpaceTool]]:
        """Builds the tool class over its host keymap, widget and settings."""
        match tool.operator:
            case Operator(invoke=Some(Pick(cursor=picked))):
                pending: Option[rna_enums.WindowCursorItems] = Some(picked)
            case Command() as command:
                pending = command.cursor_pending
            case _:
                pending = NOTHING
        widget = tool.widget.map(lambda held: identity.name(bpy.types.GizmoGroup, held.key) if isinstance(held, GizmoGroup) else rna_definition(held).identifier)
        match tool.icon:
            case Path() as packaged:
                folder = Icons.folder(identity)
                icon = (
                    Ok(folder / packaged)
                    .filter_with(lambda file: file.suffix == ".dat" and file.is_file(), lambda _: Fault.of(Reason.ABSENT, folder, member=packaged))
                    .map(lambda file: str(file.with_suffix("")))
                )
            case str(name):
                icon = Ok(name)

        def realizing(rows: tuple[RowContent, ...]) -> Outcome[Option[RowDraw]]:
            """Realizes declared rows into one draw, Nothing while none is declared."""
            return realized(rows, identity).map(Some) if rows else Ok(NOTHING)

        def built(draws: tuple[Option[RowDraw], Option[RowDraw], Option[RowDraw]], located: str) -> type[bpy.types.WorkSpaceTool]:
            name, operator = identity.name(bpy.types.Operator, tool.key), idname(identity, tool.operator)
            native = {
                "bl_space_type": self.space,
                "bl_context_mode": self.mode.to_optional(),
                "bl_idname": name,
                "bl_label": label(tool.key),
                "bl_description": tool.description.to_optional(),
                "bl_icon": located,
                "bl_cursor": tool.cursor.or_else(pending).to_optional(),
                "bl_widget": widget.to_optional(),
                "bl_widget_properties": list(tool.widget_properties),
                "bl_options": set(tool.options),
                "bl_brush_type": tool.brush_type.to_optional(),
                "bl_data_block": tool.data_block.to_optional(),
                "bl_keymap": keymap,
                "bl_operator": operator,
                "draw_settings": partial(draw_tool_settings, operator, draws),
                "draw_cursor": pointer.map(lambda callback: lambda _context, _tool, xy: callback("POST_PIXEL", Some(xy))).to_optional(),
            }
            return type(name, (bpy.types.WorkSpaceTool,), native)

        drawn = paired(realizing(tool.settings), realizing(tool.widget_settings), realizing(tool.extra_settings))
        return combined(built, drawn, icon)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CLASSES]


@contextmanager
def registered[S](tools: Tools[S], identity: Identity, pointers: tuple[Option[DrawCallback], ...]) -> Generator[Outcome[None]]:
    """Registers each tool after the one before for the scope, stopping at the first refusal."""
    with ExitStack() as stack:

        def placed(previous: str | None, entry: tuple[Tool[S], Option[DrawCallback]]) -> Outcome[str | None]:
            tool, pointer = entry
            name = identity.name(bpy.types.Operator, tool.key)
            keymap_name = " ".join((tools.space, *tools.mode.to_list(), name))
            first = previous is None
            after = (set(tools.after) or None) if previous is None else {previous}

            def installed(cls: type[bpy.types.WorkSpaceTool]) -> Outcome[str | None]:
                return (
                    catch(bpy.utils.register_tool, exception=Exception)(cls, after=after, separator=tools.separator and first, group=tools.group and first)
                    .map(lambda _: stack.callback(bpy.utils.unregister_tool, cls))
                    .map(lambda _: name)
                    .map_error(partial(Fault.of, HostReason.UNREGISTERED, cls))
                )

            return (
                resolved(identity, tool.bindings)
                .bind(lambda rows: stack.enter_context(tool_keymap(keymap_name, tools.space, rows)))
                .bind(lambda keymap: tools.tool_class(identity, tool, pointer, keymap))
                .bind(installed)
            )

        def next_tool(prior: Outcome[str | None], entry: tuple[Tool[S], Option[DrawCallback]]) -> Outcome[str | None]:
            return prior.bind(lambda name: placed(name, entry))

        yield reduce(next_tool, zip(tools.tools, pointers), Ok(None)).map(lambda _: None)


# --- [DRAWING]


def draw_tool_settings(
    operator: str, draws: tuple[Option[RowDraw], Option[RowDraw], Option[RowDraw]], context: bpy.types.Context, layout: bpy.types.UILayout, tool: bpy.types.WorkSpaceTool, *, extra: bool = False
) -> None:
    """Draws the header settings and the extra options popover button, or the extra settings inside that popover."""

    def every(layout: bpy.types.UILayout, properties: Struct, _context: bpy.types.Context) -> None:
        visible = (prop.identifier for prop in properties.bl_rna.properties if not prop.is_hidden)
        seq.iter(lambda identifier: layout.prop(properties, identifier))(visible)

    settings, widgeted, extras = draws
    properties = tool.operator_properties(operator)
    match extra:
        case True:
            seq.iter(lambda draw: draw(layout, properties, context))(extras.to_list())
        case False:
            settings.default_value(every)(layout, properties, context)
            seq.iter(lambda draw: draw(layout, tool.gizmo_group_properties(tool.widget), context))(widgeted.filter(lambda _: bool(tool.widget)).to_list())
            seq.iter(lambda _: layout.popover(TOPBAR_PT_tool_settings_extra.bl_idname, text="..."))(extras.to_list())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Tool", "Tools"]
