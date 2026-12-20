"""Workspace tools an extension registers into a toolbar."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from functools import partial
from pathlib import Path
from typing import Literal, TYPE_CHECKING

from bl_ui.space_toolsystem_common import ToolDef
from bl_ui.space_topbar import TOPBAR_PT_tool_settings_extra
import bpy
from expression import NOTHING, Ok, Option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.addons.commands.operators import Command, Operator, Pick
from rasm.addons.commands.placements import idname, Placement
from rasm.addons.input.keymaps import Bindings, resolved, tool_keymap
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.acquisitions import each, Tier
from rasm.addons.registration.declarations import acquired_rows, Acquisitions
from rasm.datablocks.errors import HostReason
from rasm.datablocks.ids.marks import Key
from rasm.datablocks.operators import Operation
from rasm.datablocks.rna.paths import rna_definition, Struct
from rasm.editors.drawing.handlers import DrawCallback, Overlay
from rasm.editors.elements.gizmos.groups import GizmoGroup
from rasm.editors.layout.rows import realized, RowContent, RowDraw
from rasm.editors.resources.icons import Icons
from rasm.records.faults import combined, Fault, Outcome, paired, Reason
from rasm.records.fields import label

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
    widget: Option[str | GizmoGroup | type[bpy.types.GizmoGroup]] = NOTHING
    widget_properties: tuple[tuple[str, object], ...] = ()
    pointer: Option[Overlay[S]] = NOTHING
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
        tools = tuple((tool, tool.pointer.map(lambda drawing: drawing.acquired(identity)).default_value(((), None))) for tool in self.tools)
        held = tuple(
            row
            for tool, (rows, _) in tools
            for row in (
                *(widget for widget in tool.widget.to_list() if isinstance(widget, GizmoGroup)),
                *rows,
                *acquired_rows((tool.operator, *(placement for _, placement in tool.bindings), *tool.settings, *tool.widget_settings, *tool.extra_settings)),
            )
        )
        return (*held, (Tier.INTERFACE, self._registered(identity, tuple((tool, pointer) for tool, (_, pointer) in tools))))

    def _tool_class(self, identity: Identity, tool: Tool[S], pointer: DrawCallback | None, keymap: str | None) -> Outcome[type[bpy.types.WorkSpaceTool]]:
        """Builds the tool class over its host keymap, widget and settings."""
        match tool.operator:
            case Operator(invoke=Some(Pick(cursor=picked))):
                pending: Option[rna_enums.WindowCursorItems] = Some(picked)
            case Command() as command:
                pending = command.cursor_pending
            case _:
                pending = NOTHING

        def widget_name(widget: str | GizmoGroup | type[bpy.types.GizmoGroup]) -> str:
            match widget:
                case str(identifier):
                    return identifier
                case GizmoGroup(key=key):
                    return identity.name(bpy.types.GizmoGroup, key)
                case _:
                    return rna_definition(widget).identifier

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
                "bl_widget": tool.widget.map(widget_name).to_optional(),
                "bl_widget_properties": list(tool.widget_properties),
                "bl_options": set(tool.options),
                "bl_brush_type": tool.brush_type.to_optional(),
                "bl_data_block": tool.data_block.to_optional(),
                "bl_keymap": keymap,
                "bl_operator": operator,
                "draw_settings": partial(draw_tool_settings, operator, draws),
                "draw_cursor": (lambda _context, _tool, xy: pointer(Some(xy))) if pointer is not None else None,
            }
            return type(name, (bpy.types.WorkSpaceTool,), native)

        drawn = paired(realizing(tool.settings), realizing(tool.widget_settings), realizing(tool.extra_settings))
        return combined(built, drawn, icon)

    @contextmanager
    def _registered(self, identity: Identity, tools: tuple[tuple[Tool[S], DrawCallback | None], ...]) -> Generator[Outcome[None]]:
        names = tuple(identity.name(bpy.types.Operator, tool.key) for tool, _ in tools)
        with ExitStack() as stack:

            def placed(entry: tuple[tuple[Tool[S], DrawCallback | None], str, str | None]) -> Outcome[None]:
                (tool, pointer), name, previous = entry
                first = previous is None
                after = (previous,) if previous is not None else set(self.after) or None
                keymap = " ".join((self.space, *self.mode.to_list(), name))

                def installed(cls: type[bpy.types.WorkSpaceTool]) -> Outcome[None]:
                    return (
                        catch(bpy.utils.register_tool, exception=Exception)(cls, after=after, separator=self.separator and first, group=self.group and first)
                        .map(lambda _: stack.callback(bpy.utils.unregister_tool, cls))
                        .map(lambda _: None)
                        .map_error(partial(Fault.of, HostReason.UNREGISTERED, cls))
                    )

                return (
                    resolved(identity, tool.bindings)
                    .bind(lambda rows: stack.enter_context(tool_keymap(keymap, self.space, rows)))
                    .bind(lambda registered: self._tool_class(identity, tool, pointer, registered))
                    .bind(installed)
                )

            yield each(placed, zip(tools, names, (None, *names[:-1]), strict=True))


# --- [OPERATIONS] -----------------------------------------------------------------------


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


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["Tool", "Tools", "draw_tool_settings"]
