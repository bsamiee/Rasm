"""File handlers and editor drop targets."""

from collections.abc import Callable
from typing import TYPE_CHECKING

import bpy
from bpy_extras.io_utils import poll_file_object_drop
from expression import NOTHING, Option, option
import msgspec

from rasm.addons.commands.operators import Operator
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.records.fields import Identifier
from rasm.records.names import label

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class Interchange[I: bpy.types.PropertyGroup, E: bpy.types.PropertyGroup](msgspec.Struct, frozen=True, kw_only=True):
    """Combined `FileHandler` registered with import and/or export operators."""

    key: Identifier
    extensions: tuple[str, ...]
    importing: Option[Operator[I]] = NOTHING
    exporting: Option[Operator[E]] = NOTHING
    drop: Callable[[bpy.types.Context], bool] = poll_file_object_drop
    collection_import: bool = False
    title: Option[str] = NOTHING

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns operators and `FileHandler` class with acronym-preserving label and optional collection import."""
        name = identity.name(bpy.types.FileHandler, self.key)
        kind: type[bpy.types.FileHandler] = type(
            name,
            (bpy.types.FileHandler,),
            {
                "bl_idname": name,
                "bl_label": self.title.default_with(lambda: label(self.key)),
                "bl_file_extensions": ";".join(self.extensions),
                "bl_collection_import_enabled": self.collection_import,
                **self.importing.map(
                    lambda operator: {"bl_import_operator": identity.name(bpy.types.Operator, operator.key), "poll_drop": classmethod(lambda _cls, context: self.drop(context))}
                ).default_value({}),
                **self.exporting.map(lambda operator: {"bl_export_operator": identity.name(bpy.types.Operator, operator.key)}).default_value({}),
            },
        )
        return (*self.importing.to_list(), *self.exporting.to_list(), kind)


# --- [OPERATIONS] -----------------------------------------------------------------------


def dropped_in(spaces: frozenset["rna_enums.SpaceTypeItems"], context: bpy.types.Context) -> bool:
    """Returns whether a drop targets an editor of the given space types."""
    return option.of_optional(context.area).filter(lambda area: area.type in spaces).is_some()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Interchange", "dropped_in"]
