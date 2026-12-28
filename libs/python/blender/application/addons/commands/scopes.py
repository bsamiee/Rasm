"""Operator properties for choosing the Blender IDs an edit reaches."""

from typing import Final, Protocol

import bpy

from rasm.datablocks.ids.scopes import Scope
from rasm.datablocks.rna.enums import case_choices
from rasm.datablocks.rna.values import converted_value
from rasm.records.faults import Outcome
from rasm.records.structs import Case

# --- [VALUES] ---------------------------------------------------------------------------

SCOPE_COLLECTION: Final = bpy.props.StringProperty(name="Collection", description="Collection whose objects a collection scope reaches")
SCOPES: Final = case_choices(Scope)

# --- [TYPES] ----------------------------------------------------------------------------


class ScopeForm(Protocol):
    """Operator form declaring `scope_choice` and `SCOPE_COLLECTION`."""

    scope: str
    collection: str


# --- [OPERATIONS] -----------------------------------------------------------------------


def scope_choice(default: type[Scope]) -> bpy.props._PropertyDeferred:
    """Returns the scope enum an operator form declares beside `SCOPE_COLLECTION`, defaulting to one case."""
    return bpy.props.EnumProperty(name="Scope", description="Owners the operator reaches", items=SCOPES, default=default.__struct_config__.tag)


def chosen(form: ScopeForm) -> Outcome[Scope]:
    """Returns the scope a form's choice names, a collection's objects by its name, outside fault for a choice naming no scope."""
    return converted_value({Case.__struct_config__.tag_field: form.scope, "collection": form.collection}, Scope, form)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SCOPE_COLLECTION", "ScopeForm", "chosen", "scope_choice"]
