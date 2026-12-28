"""Draw settings and values in rows under named columns."""

from collections.abc import Callable
from functools import partial
from pathlib import PurePath
from typing import TYPE_CHECKING

import bpy
from expression import Ok, option, Some
from expression.collections import seq
import msgspec

from rasm.addons.commands.operators import Draw
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import acquired_rows, Acquisitions
from rasm.datablocks.ids.scopes import Scoped
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import parsed_path
from rasm.datablocks.rna.structs import BpyStruct, rna_definition
from rasm.editors.interface.data_paths import mixed_label
from rasm.editors.interface.items import Content, drawing
from rasm.editors.interface.properties import Control, value_columns
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class SettingsTable(msgspec.Struct, frozen=True, kw_only=True):
    """A row per setting and a column per owner of a scope, a setting whose owners differ marked as mixed.

    A path to a group of settings gives a row for each. `compound` keeps pointers of a type whole and draws them through a control, and `beside` adds an item to each cell of a setting.
    """

    scope: Scoped
    settings: tuple[str, ...]
    compound: tuple[tuple[type[BpyStruct], Control], ...] = ()
    beside: Callable[[Descriptor], Content] | None = None

    def acquisitions(self, _identity: Identity, /) -> Outcome[Acquisitions]:
        """Acquires what the added items reach."""
        return self._leaves().map(lambda found: acquired_rows(() if self.beside is None else map(self.beside, found)))

    def _leaves(self) -> Outcome[tuple[Descriptor, ...]]:
        kinds = tuple(kind for kind, _ in self.compound)
        found = accumulated(parsed_path(path).bind(lambda steps: Descriptor.resolve(self.scope.owner_type, steps, bpy.types.Property)) for path in self.settings)
        return found.map(lambda settings: tuple(leaf for setting in settings for leaf in setting.leaves(kinds)))

    def drawn(self, identity: Identity, /) -> Outcome[Draw[BpyStruct]]:
        """Resolves the settings and what each cell draws once."""
        owner = self.scope.owner_type
        named = option.of_optional(rna_definition(owner).name_property).to_result_with(lambda: Fault.of(Reason.ABSENT, owner, member="name_property"))

        def celled(setting: Descriptor) -> Outcome[tuple[Descriptor, Control | None, Draw[BpyStruct] | None]]:
            target = setting.prop.fixed_type if isinstance(setting.prop, bpy.types.PointerProperty) else None
            control = next((draw for expected, draw in self.compound if isinstance(target, expected)), None)
            return Ok((setting, control, None)) if self.beside is None else drawing(identity, (self.beside(setting),)).map(lambda draw: (setting, control, draw))

        return combined(named, self._leaves().bind(lambda leaves: accumulated(map(celled, leaves)))).map(partial(partial, self._shown))

    def _shown(
        self,
        name: bpy.types.StringProperty,
        rows: tuple[tuple[Descriptor, Control | None, Draw[BpyStruct] | None], ...],
        layout: bpy.types.UILayout,
        context: bpy.types.Context,
        _data: BpyStruct,
        identity: Identity,
    ) -> None:
        owners = identity.telemetry.settled(self.scope.owners(context)).default_value(())
        if not owners:
            return
        _, heads = _columns(layout, len(owners))
        for owner in owners:
            heads.label(text=getattr(owner, name.identifier), translate=False)
        for setting, control, beside in rows:
            names, cells = _columns(layout, len(owners))
            names.alignment = "RIGHT"
            mixed = mixed_label(setting, owners)
            names.label(text=setting.prop.name if mixed is None else mixed, text_ctxt=setting.prop.translation_context, translate=mixed is None)
            for owner in owners:
                _cell(cells.column(), setting, control, beside, context, owner, identity)


class TableRow(msgspec.Struct, frozen=True, kw_only=True):
    """Label of a row, the name of its data where data is stated, and what each column draws."""

    label: str | BpyStruct
    cells: tuple[Callable[[bpy.types.UILayout], None] | None, ...] = ()
    depth: int = 0
    icon: "rna_enums.IconItems" = "NONE"


class Table(msgspec.Struct, frozen=True, kw_only=True):
    """Column titles and rows read each redraw, a row indented by its depth. `marks` draw beside the label over the row's data."""

    read: Callable[[Identity, bpy.types.Context], Outcome[tuple[tuple[str, ...], tuple[TableRow, ...]]]]
    marks: tuple[Content, ...] = ()

    @staticmethod
    def paths(read: Callable[[Identity, bpy.types.Context], Outcome[tuple[PurePath, ...]]], /) -> "Table":
        """Lists files under their folders, each folder once."""

        def listed(found: tuple[PurePath, ...]) -> tuple[tuple[str, ...], tuple[TableRow, ...]]:
            files = {path.parts for path in found}
            nodes = sorted({parts[:end] for parts in files for end in range(1, len(parts) + 1)})
            return (), tuple(TableRow(label=node[-1], depth=len(node) - 1, icon="FILE_BLANK" if node in files else "FILE_FOLDER") for node in nodes)

        return Table(read=lambda identity, context: read(identity, context).map(listed))

    def acquisitions(self, _identity: Identity, /) -> Acquisitions:
        """Acquires what the marks reach."""
        return acquired_rows(self.marks)

    def drawn(self, identity: Identity, /) -> Outcome[Draw[BpyStruct]]:
        """Realizes the marks once."""
        return drawing(identity, self.marks).map(partial(partial, self._shown))

    def _shown(self, marks: Draw[BpyStruct], layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, identity: Identity) -> None:
        titles, rows = identity.telemetry.settled(self.read(identity, context)).default_value(((), ()))
        if titles:
            _, heads = _columns(layout, len(titles))
            for title in titles:
                heads.label(text=title, translate=False)
        for row in rows:
            names, cells = _columns(layout, len(titles)) if titles else (layout.row(align=True), None)
            for _ in range(row.depth):
                names.label(text="", icon="BLANK1")
            named = None if isinstance(row.label, str) else rna_definition(row.label).name_property
            names.label(text=row.label if isinstance(row.label, str) else "" if named is None else getattr(row.label, named.identifier), icon=row.icon, translate=False)
            if not isinstance(row.label, str):
                marks(names, context, row.label, identity)
            if cells is not None:
                seq.iter(lambda place: place(cells.row(align=True)))(place or _empty for place in row.cells)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _columns(layout: bpy.types.UILayout, count: int, /) -> tuple[bpy.types.UILayout, bpy.types.UILayout]:
    names, values = value_columns(layout)
    return names, values.grid_flow(row_major=True, columns=count, even_columns=True, align=True)


def _empty(_layout: bpy.types.UILayout, /) -> None: ...


def _cell(layout: bpy.types.UILayout, setting: Descriptor, control: Control | None, beside: Draw[BpyStruct] | None, context: bpy.types.Context, owner: BpyStruct, identity: Identity, /) -> None:
    """Draws a value with its added item beside it, or above a control that needs the width."""
    name = setting.prop.identifier
    for held in setting.owner_of(context, Some(owner)).to_list():
        line = layout if beside is None else layout.row(align=True)
        if control is None:
            line.prop(held, name, text="", index=setting.array_index.default_value(-1))
        if beside is not None:
            beside(line, context, owner, identity)
        if control is not None:
            control(layout, held, name, identity)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SettingsTable", "Table", "TableRow"]
