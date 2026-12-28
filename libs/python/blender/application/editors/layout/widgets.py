"""Native Blender layout widgets over members, operators, and popovers."""

from functools import partial

import bpy
from expression import NOTHING, Option

from rasm.addons.addon import Addon
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.operator import OperatorType
from rasm.addons.registration.declarations import Declarations, declared_by
from rasm.datablocks.operators import OperatorFunction
from rasm.datablocks.rna.structs import BpyStruct
from rasm.editors.layout.members import bound, LocatedMembers, Member
from rasm.editors.layout.rows import ConditionalRow, realized, RowContent, RowDraw
from rasm.records.faults import Outcome

# --- [TYPES] ----------------------------------------------------------------------------


class FilePath(ConditionalRow, frozen=True, kw_only=True):
    """File picker bound to an RNA string."""

    target: Member
    open_operator: Option[OperatorType | OperatorFunction | str] = NOTHING
    filter_glob: str = ""
    placeholder: str = ""
    text: str = ""
    split_name: bool = False

    def declarations(self, _addon: Addon, /) -> Declarations:
        """Acquires the member's attachment and any extension command opening its file."""
        return declared_by((self.target, *self.open_operator.to_list()))

    def drawn(self, addon: Addon, /) -> Outcome[RowDraw]:
        """Locates and binds the target string member and resolves `open_operator`."""
        opener = self.open_operator.map(lambda op: op if isinstance(op, str) else OperatorCall.of(op).idname(addon)).default_value("")
        return bound(
            addon,
            (self.target,),
            lambda held, layout, _holder, _context: layout.template_filepath(
                *held[0][1], open=opener, filter_glob=self.filter_glob, text=self.text, placeholder=self.placeholder, split_name=self.split_name
            ),
        )


class LightLinking(ConditionalRow, frozen=True, kw_only=True):
    """Light-linking collection and controls that share its button context."""

    target: Member
    controls: tuple[RowContent, ...] = ()

    def declarations(self, _addon: Addon, /) -> Declarations:
        """Acquires the collection's attachment and controls sharing its layout."""
        return declared_by((self.target, *self.controls))

    def drawn(self, addon: Addon, /) -> Outcome[RowDraw]:
        """Locates and binds the light-linking collection member and any sibling controls."""

        def place(controls: RowDraw, held: LocatedMembers, layout: bpy.types.UILayout, holder: BpyStruct, context: bpy.types.Context) -> None:
            container = layout.row() if self.controls else layout
            container.column().template_light_linking_collection(container, *held[0][1])
            if self.controls:
                controls(container.column(align=True), holder, context)

        return realized(self.controls, addon).bind(lambda controls: bound(addon, (self.target,), partial(place, controls)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FilePath", "LightLinking"]
