"""Native Blender layout widgets over members, operators, and popovers."""

from functools import partial

import bpy
from expression import NOTHING, Option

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
        return bound(
            identity,
            (self.target,),
            lambda held, layout, _holder, _context: layout.template_filepath(
                *held[0][1], open=opener, filter_glob=self.filter_glob, text=self.text, placeholder=self.placeholder, split_name=self.split_name
            ),
        )


class LightLinking(ConditionalRow, frozen=True, kw_only=True):
    """Blender 5.4 `UILayout.template_light_linking_collection(context_layout, data, property)` over a shared `context_layout`."""

    target: Member
    controls: tuple[RowContent, ...] = ()

    def acquisitions(self, _identity: Identity, /) -> Acquisitions:
        """Acquires the collection's attachment and controls sharing its layout."""
        return acquired_rows((self.target, *self.controls))

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Locates and binds the light-linking collection member and any sibling controls."""

        def place(controls: RowDraw, held: LocatedMembers, layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
            container = layout.row() if self.controls else layout
            container.column().template_light_linking_collection(container, *held[0][1])
            if self.controls:
                controls(container.column(align=True), holder, context)

        return realized(self.controls, identity).bind(lambda controls: bound(identity, (self.target,), partial(place, controls)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FilePath", "LightLinking"]
