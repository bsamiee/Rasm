"""File handlers that send dropped files, and a collection's files, to an add-on's operators."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, nullcontext
from typing import Final, TYPE_CHECKING

import bpy
from bpy_extras.io_utils import poll_file_object_drop
from expression import Ok
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.operators.operator import OperatorType
from rasm.addons.registration.classes import Interface
from rasm.addons.registration.declarations import Declarations
from rasm.records.faults import Outcome
from rasm.records.fields import Identifier
from rasm.records.names import label

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class FileHandler(msgspec.Struct, frozen=True, kw_only=True):
    """Operators that read and write files of some suffixes, offered for files dropped on Blender and for collections.

    `drop` names the editors that take a dropped file, or tests the context. Blender asks which handler to use when two take one file,
    so an `exclusive` handler takes its suffixes away from the add-on's others.
    """

    key: Identifier
    extensions: tuple[str, ...]
    importing: OperatorType | None = None
    exporting: OperatorType | None = None
    drop: "frozenset[rna_enums.SpaceTypeItems] | Callable[[bpy.types.Context], bool]" = poll_file_object_drop
    collection_import: bool = False
    exclusive: bool = False
    label: str = ""

    def declarations(self, addon: Addon, /) -> Declarations:
        """Register the operators, then the handler over the suffixes no exclusive one took."""
        name, drop = addon.name(bpy.types.FileHandler, self.key), self.drop

        def poll_drop(_cls: type[bpy.types.FileHandler], context: bpy.types.Context) -> bool:
            return (context.area is not None and context.area.type in drop) if isinstance(drop, frozenset) else drop(context)

        def classes() -> Outcome[tuple[type[bpy.types.FileHandler], ...]]:
            taken = frozenset(suffix for key, suffixes in EXCLUSIVE[addon].items() if key != self.key for suffix in suffixes)
            members = {
                "bl_idname": name,
                "bl_label": self.label or label(self.key),
                "bl_file_extensions": ";".join(suffix for suffix in self.extensions if suffix not in taken),
                "bl_collection_import_enabled": self.collection_import,
                **({"bl_import_operator": self.importing.idname(addon), "poll_drop": classmethod(poll_drop)} if self.importing is not None else {}),
                **({"bl_export_operator": self.exporting.idname(addon)} if self.exporting is not None else {}),
            }
            return Ok((type(name, (bpy.types.FileHandler,), members),))

        return (*(operator for operator in (self.importing, self.exporting) if operator is not None), EXCLUSIVE, *((self._claimed(addon),) if self.exclusive else ()), Interface(classes))

    @contextmanager
    def _claimed(self, addon: Addon, /) -> Generator[Outcome[None]]:
        claims = EXCLUSIVE[addon]
        claims[self.key] = self.extensions
        try:
            yield Ok(None)
        finally:
            del claims[self.key]


# --- [COMPOSITION] ----------------------------------------------------------------------

EXCLUSIVE: Final = Resource[dict[Identifier, tuple[str, ...]]](made=lambda _addon: nullcontext({}))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FileHandler"]
