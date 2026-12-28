"""Tables of setting cells and tree rows over layout rows."""

from collections.abc import Callable
from functools import partial
from pathlib import PurePath

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import acquired_rows, Acquisitions
from rasm.datablocks.ids.scopes import Scoped
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.structs import bpy_type, BpyStruct, rna_definition, RnaOwner
from rasm.editors.layout.containers import split
from rasm.editors.layout.members import marked
from rasm.editors.layout.rows import ConditionalRow, realized, RowContent, RowDraw
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------


class SettingsTable(ConditionalRow, frozen=True, kw_only=True):
    """Setting rows across the owners of an edit scope, each compound pointer drawn through its host editor under the cell action."""

    scope: Scoped
    settings: tuple[RnaPath, ...]
    compound: tuple[tuple[type[BpyStruct], Callable[[bpy.types.UILayout, RnaOwner, str], None]], ...] = ()
    action: Option[Callable[[Identity, Descriptor], Outcome[RowDraw]]] = NOTHING

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Resolves the leaf settings, their cells, and the owner name property once into the table draw."""
        owner_type = self.scope.owner_type
        kinds = tuple(kind for kind, _ in self.compound)

        def celled(setting: Descriptor) -> Outcome[tuple[Descriptor, RowDraw]]:
            action = accumulated(build(identity, setting) for build in self.action.to_list())
            match setting.prop:
                case bpy.types.PointerProperty(fixed_type=bpy.types.Struct() as schema):
                    kind = bpy_type(bpy.types.bpy_struct, schema.identifier).to_option()
                    editor = kind.bind(lambda actual: option.of_optional(next((draw for expected, draw in self.compound if issubclass(actual, expected)), None)))
                case _:
                    editor = NOTHING
            return action.map(lambda extra: (setting, partial(setting_cell, setting, editor.to_optional(), extra)))

        named = option.of_optional(rna_definition(owner_type).name_property).to_result_with(lambda: Fault.of(Reason.ABSENT, owner_type, member="name_property"))
        settings = accumulated(Descriptor.resolve(owner_type, path, bpy.types.Property) for path in self.settings).map(lambda found: tuple(leaf for each in found for leaf in each.leaves(kinds)))
        return combined(named, settings.bind(lambda found: accumulated(map(celled, found)))).map(partial(partial, self.shown, identity))

    def shown(
        self, identity: Identity, name: bpy.types.StringProperty, held: tuple[tuple[Descriptor, RowDraw], ...], layout: bpy.types.UILayout, _holder: BpyStruct, context: bpy.types.Context
    ) -> None:
        """Draws owner names over one row of cells per setting across the scope's owners."""

        def drawn_table(owners: tuple[BpyStruct, ...]) -> None:
            heads = grid(layout, len(owners))[1]
            seq.iter(lambda owner: heads.label(text=getattr(owner, name.identifier), translate=False))(owners)

            def drawn_row(entry: tuple[Descriptor, RowDraw]) -> None:
                setting, drawing = entry
                names, cells = grid(layout, len(owners))
                names.alignment = "RIGHT"
                mixed = marked(setting, owners)
                names.label(text=mixed.default_value(setting.prop.name), text_ctxt=setting.prop.translation_context, translate=mixed.is_none())
                seq.iter(lambda owner: drawing(cells.column(), owner, context))(owners)

            seq.iter(drawn_row)(held)

        seq.iter(drawn_table)(identity.telemetry.settled(self.scope.owners(context)).to_list())


class Tree(ConditionalRow, frozen=True, kw_only=True):
    """Resolved paths listed once per prefix, indented by depth, files and folders under their icons."""

    paths: Callable[[bpy.types.Context], Outcome[tuple[PurePath, ...]]]

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Returns the tree draw over the paths read each redraw."""
        return Ok(partial(self.shown, identity))

    def shown(self, identity: Identity, layout: bpy.types.UILayout, _holder: BpyStruct, context: bpy.types.Context) -> None:
        """Draws every path prefix once in order, indented by depth."""

        def drawn_tree(paths: tuple[PurePath, ...]) -> None:
            files = {path.parts for path in paths}
            nodes = sorted({parts[:end] for parts in files for end in range(1, len(parts) + 1)})

            def drawn_node(node: tuple[str, ...]) -> None:
                line = layout.row(align=True)
                indented(line, len(node) - 1)
                line.label(text=node[-1], icon="FILE_BLANK" if node in files else "FILE_FOLDER", translate=False)

            seq.iter(drawn_node)(nodes)

        seq.iter(drawn_tree)(identity.telemetry.settled(self.paths(context)).to_list())


class TreeTable[L: BpyStruct, C: BpyStruct](ConditionalRow, frozen=True, kw_only=True):
    """Tree rows indented by depth under the column owners' names."""

    tree: Callable[[bpy.types.Context], tuple[tuple[str, ...], tuple[tuple[int, L, tuple[Option[C], ...]], ...]]]
    cell: Callable[[bpy.types.UILayout, str, C, L], Outcome[None]]
    marks: tuple[RowContent, ...] = ()

    @property
    def children(self) -> tuple[RowContent, ...]:
        """Mark rows."""
        return self.marks

    def acquisitions(self, _identity: Identity, /) -> Acquisitions:
        """Acquires the mark rows."""
        return acquired_rows(self.marks)

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Realizes the marks once into the tree draw."""
        return realized(self.marks, identity).map(lambda marks: partial(self.shown, identity, marks))

    def shown(self, identity: Identity, marks: RowDraw, layout: bpy.types.UILayout, _holder: BpyStruct, context: bpy.types.Context) -> None:
        """Draws column owner names, then each branch with its cells."""
        owners, branches = self.tree(context)
        heads = grid(layout, len(owners))[1]
        seq.iter(lambda owner: heads.label(text=owner, translate=False))(owners)

        def drawn_branch(entry: tuple[int, L, tuple[Option[C], ...]]) -> None:
            depth, label, cells = entry
            names, row = grid(layout, len(owners))
            indented(names, depth)
            seq.iter(lambda named: names.label(text=getattr(label, named.identifier), translate=False))(option.of_optional(rna_definition(label).name_property).to_list())
            marks(names, label, context)

            def drawn_cell(cell: tuple[str, Option[C]]) -> None:
                owner, found = cell
                line = row.row(align=True)
                seq.iter(lambda each: identity.telemetry.faulted(self.cell(line, owner, each, label)))(found.to_list())

            seq.iter(drawn_cell)(zip(owners, cells))

        seq.iter(drawn_branch)(branches)


# --- [OPERATIONS] -----------------------------------------------------------------------


def indented(layout: bpy.types.UILayout, depth: int) -> None:
    """Draws one empty icon cell per level of indentation."""
    seq.iter(lambda _: layout.label(text="", icon="BLANK1"))(range(depth))


def grid(layout: bpy.types.UILayout, columns: int) -> tuple[bpy.types.UILayout, bpy.types.UILayout]:
    """Places the label cell beside an even grid of one value column per owner."""
    names, values = split(layout)
    return names, values.grid_flow(row_major=True, columns=columns, even_columns=True, align=True)


def setting_cell(
    setting: Descriptor, editor: Callable[[bpy.types.UILayout, RnaOwner, str], None] | None, action: tuple[RowDraw, ...], layout: bpy.types.UILayout, holder: BpyStruct, context: bpy.types.Context
) -> None:
    """Places compact actions beside a native field or above a compound control."""
    owners = setting.owner_of(context, Some(holder)).to_list()
    name = setting.prop.identifier
    match editor:
        case None:
            line = layout.row(align=True) if action else layout
            seq.iter(lambda owner: line.prop(owner, name, text="", index=setting.array_index.default_value(-1)))(owners)
            seq.iter(lambda draw: draw(line, holder, context))(action)
        case _:

            def edited(owner: RnaOwner) -> None:
                seq.iter(lambda draw: draw(layout.row(align=True), holder, context))(action)
                editor(layout, owner, name)

            seq.iter(edited)(owners)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SettingsTable", "Tree", "TreeTable"]
