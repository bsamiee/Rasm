"""Settings with which a user chooses the data-blocks an operator reaches."""

from typing import Annotated

import bpy

from rasm.datablocks.ids.scopes import Scope
from rasm.datablocks.rna.enums import enum_items
from rasm.records.faults import converted_value, Outcome
from rasm.records.structs import Case

# --- [TYPES] ----------------------------------------------------------------------------


class ScopeForm(bpy.types.PropertyGroup):
    """Form with a scope to choose, and the collection a collection scope names.

    A form deriving from it declares `scope: Annotated[str, ScopeForm.choice(Scenes)]` to open on another scope.
    """

    @staticmethod
    def choice(default: type[Scope]) -> bpy.props._PropertyDeferred:
        """Return the scope setting with its first choice."""
        return bpy.props.EnumProperty(name="Scope", description="Owners the operator reaches", items=enum_items(Scope), default=default.__struct_config__.tag)

    scope: Annotated[str, bpy.props.EnumProperty(name="Scope", description="Owners the operator reaches", items=enum_items(Scope))]
    collection: Annotated[str, bpy.props.StringProperty(name="Collection", description="Collection whose objects a collection scope reaches")]

    @staticmethod
    def chosen(form: "ScopeForm", /) -> Outcome[Scope]:
        """Return the chosen scope, refusing a choice that names none."""
        return converted_value(Scope, form, {Case.__struct_config__.tag_field: form.scope, "collection": form.collection})


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ScopeForm"]
