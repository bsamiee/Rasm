"""Native Blender layout widgets over members, operators, and popovers."""

from collections.abc import Callable
from functools import partial
from typing import Literal

import bpy
from expression import NOTHING, Ok, Option, Some

from rasm.records.faults import Outcome

from ...commands.native import Operation
from ...commands.operators import Command
from ...commands.placements import idname
from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import acquired_rows, Acquisitions
from ...data.rna.paths import Struct
from .members import bound, LocatedMembers, Member
from .rows import ConditionalRow, realized, RowContent, RowDraw

# --- [MODELS] ---------------------------------------------------------------------------


class FilePath(ConditionalRow, frozen=True, kw_only=True):
    """Blender 5.4 `UILayout.template_filepath` bound to a file-path string member."""

    target: Member
    open_operator: Option[Command | Operation | str] = NOTHING
    filter_glob: str = ""
    placeholder: str = ""
    text: str = ""
    split_name: bool = False

    def acquisitions(self, _identity: Identity, /) -> Acquisitions:
        """Acquires the member's attachment and any extension command opening its file."""
        return acquired_rows((self.target, *self.open_operator.to_list()))

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Locates and binds the target string member and resolves `open_operator`."""
        opener = self.open_operator.map(lambda op: op if isinstance(op, str) else idname(identity, op)).default_value("")
        return bound(identity, (self.target,), partial(self.shown, opener))

    def shown(self, opener: str, held: LocatedMembers, layout: bpy.types.UILayout, _holder: Struct, _context: bpy.types.Context) -> None:
        """Draws `template_filepath` with open operator and glob filter."""
        _, (owner, prop_name) = held[0]
        layout.template_filepath(owner, prop_name, open=opener, filter_glob=self.filter_glob, text=self.text, placeholder=self.placeholder, split_name=self.split_name)


class Progress(ConditionalRow, frozen=True, kw_only=True):
    """Blender 5.4 `UILayout.progress` bar or ring indicator."""

    factor: float | Callable[[bpy.types.Context], float]
    text: str | Callable[[bpy.types.Context], str] = ""
    kind: Literal["BAR", "RING"] = "BAR"
    translate: bool = True

    def drawn(self, _identity: Identity, /) -> Outcome[RowDraw]:
        """Returns the progress draw."""
        return Ok(self.shown)

    def shown(self, layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
        """Draws progress clamped into `[0.0, 1.0]`."""
        raw = self.factor if isinstance(self.factor, int | float) else self.factor(context)
        caption = self.text if isinstance(self.text, str) else self.text(context)
        layout.progress(text=caption, translate=self.translate, factor=min(1.0, max(0.0, raw)), type=self.kind)


class LightLinking(ConditionalRow, frozen=True, kw_only=True):
    """Blender 5.4 `UILayout.template_light_linking_collection(context_layout, data, property)` over a shared `context_layout`."""

    target: Member
    controls: tuple[RowContent, ...] = ()

    def acquisitions(self, _identity: Identity, /) -> Acquisitions:
        """Acquires the collection's attachment and controls sharing its layout."""
        return acquired_rows((self.target, *self.controls))

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Locates and binds the light-linking collection member and any sibling controls."""
        side = realized(self.controls, identity).map(Some) if self.controls else Ok(NOTHING)
        return side.bind(lambda drawn_controls: bound(identity, (self.target,), partial(LightLinking.shown, drawn_controls)))

    @staticmethod
    def shown(controls: Option[RowDraw], held: LocatedMembers, layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
        """Draws the linking collection bound to the enclosing `layout` directly when standalone, or inside one shared `row` alongside `controls`."""
        _, (owner, prop_name) = held[0]
        match controls:
            case Some(draw_controls):
                row = layout.row()
                row.column().template_light_linking_collection(row, owner, prop_name)
                draw_controls(row.column(align=True), holder, context)
            case _:
                layout.column().template_light_linking_collection(layout, owner, prop_name)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FilePath", "LightLinking", "Progress"]
