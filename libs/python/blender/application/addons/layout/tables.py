"""Draw settings and values in rows under named columns."""

from collections.abc import Callable
from functools import partial
from pathlib import PurePath
from typing import Literal, TYPE_CHECKING

import bpy
from expression import Error, Ok
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.items import Content, drawing, refusal
from rasm.addons.layout.properties import CURVES, mixed_label, template_of, value_columns
from rasm.addons.operators.operator import Draw
from rasm.addons.registration.declarations import Declarations, declared_by
from rasm.datablocks.ids.scopes import Scoped
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct, rna_definition
from rasm.records.faults import accumulated, combined, Outcome, present

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class TableRow(msgspec.Struct, frozen=True, kw_only=True):
    """Label of a row, the name of its data where data is stated, and what each column draws."""

    label: str | BpyStruct
    cells: tuple[Callable[[bpy.types.UILayout], None] | None, ...] = ()
    depth: int = 0
    icon: "rna_enums.IconItems" = "NONE"


class Table(msgspec.Struct, frozen=True, kw_only=True):
    """Column titles and rows read each redraw, a row indented by its depth.

    `marks` draw beside the label over the row's data, and `reached` names the items its cells draw, for what those register.
    """

    read: Callable[[Addon, bpy.types.Context], Outcome[tuple[tuple[str, ...], tuple[TableRow, ...]]]]
    marks: tuple[Content, ...] = ()
    reached: Callable[[], Outcome[tuple[Content, ...]]] = lambda: Ok(())
    alignment: Literal["EXPAND", "LEFT", "RIGHT"] = "EXPAND"

    @staticmethod
    def paths(read: Callable[[Addon, bpy.types.Context], Outcome[tuple[PurePath, ...]]], /) -> "Table":
        """Lists files under their folders, each folder once."""

        def listed(found: tuple[PurePath, ...]) -> tuple[tuple[str, ...], tuple[TableRow, ...]]:
            files = {path.parts for path in found}
            nodes = sorted({parts[:end] for parts in files for end in range(1, len(parts) + 1)})
            return (), tuple(TableRow(label=node[-1], depth=len(node) - 1, icon="FILE_BLANK" if node in files else "FILE_FOLDER") for node in nodes)

        return Table(read=lambda addon, context: read(addon, context).map(listed))

    @staticmethod
    def settings(scope: Scoped, paths: tuple[str, ...], /, *, beside: Callable[[Descriptor], Content] | None = None) -> "Table":
        """Returns a comparison of settings across the owners of a scope, a row per setting and a column per owner, a setting whose owners differ marked as mixed.

        A path to a group of settings gives a row for each. `beside` adds an item to each cell of a setting.
        """
        owner = scope.owner_type

        known: dict[Addon, tuple[tuple[Descriptor, Draw[BpyStruct] | None], ...]] = {}

        def leaves() -> Outcome[tuple[Descriptor, ...]]:
            found = accumulated(Descriptor.resolve(owner, path, bpy.types.Property) for path in paths)
            return found.map(lambda settings: tuple(leaf for setting in settings for leaf in setting.leaves(tuple(CURVES))))

        def rows(addon: Addon) -> Outcome[tuple[tuple[Descriptor, Draw[BpyStruct] | None], ...]]:
            if addon in known:
                return Ok(known[addon])
            return leaves().map(lambda found: known.setdefault(addon, tuple((setting, None if beside is None else drawing(addon, (beside(setting),))) for setting in found)))

        def read(addon: Addon, context: bpy.types.Context) -> Outcome[tuple[tuple[str, ...], tuple[TableRow, ...]]]:
            def compared(
                name: bpy.types.StringProperty, owners: tuple[BpyStruct, ...], settings: tuple[tuple[Descriptor, Draw[BpyStruct] | None], ...]
            ) -> tuple[tuple[str, ...], tuple[TableRow, ...]]:
                titles = tuple(getattr(held, name.identifier) for held in owners)
                return titles, tuple(
                    TableRow(
                        label=mixed_label(setting, owners) or bpy.app.translations.pgettext_iface(setting.prop.name, setting.prop.translation_context),
                        cells=tuple(partial(_draw_setting, setting, added, context, held, addon) for held in owners),
                    )
                    for setting, added in settings
                    if owners
                )

            named = present(owner, "name_property", rna_definition(owner).name_property)
            return combined(named, scope.owners(context), rows(addon)).map(compared)

        return Table(read=read, reached=lambda: leaves().map(lambda found: () if beside is None else tuple(map(beside, found))), alignment="RIGHT")

    def declarations(self, _addon: Addon, /) -> Declarations:
        """Acquires what the marks and cells reach. What a cell cannot reach shows in the table."""
        return declared_by((*self.marks, *self.reached().default_value(())))

    def drawn(self, addon: Addon, /) -> Outcome[Draw[BpyStruct]]:
        """Realizes the marks once."""
        return Ok(partial(self._shown, drawing(addon, self.marks)))

    def _shown(self, marks: Draw[BpyStruct], layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, addon: Addon) -> None:
        match self.read(addon, context):
            case Ok((titles, rows)):
                if titles:
                    _, heads = _columns(layout, len(titles))
                    for title in titles:
                        heads.label(text=title, translate=False)
                for row in rows:
                    names, cells = _columns(layout, len(titles)) if titles else (layout.row(align=True), None)
                    names.alignment = self.alignment
                    for _ in range(row.depth):
                        names.label(text="", icon="BLANK1")
                    if isinstance(row.label, str):
                        names.label(text=row.label, icon=row.icon, translate=False)
                    else:
                        named = rna_definition(row.label).name_property
                        names.label(text="" if named is None else getattr(row.label, named.identifier), icon=row.icon, translate=False)
                        marks(names, context, row.label, addon)
                    if cells is not None:
                        for draw in row.cells:
                            cell = cells.row(align=True)
                            if draw is not None:
                                draw(cell)
            case Error(faults):
                refusal(addon, faults)(layout, context, data, addon)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _columns(layout: bpy.types.UILayout, count: int, /) -> tuple[bpy.types.UILayout, bpy.types.UILayout]:
    names, values = value_columns(layout)
    return names, values.grid_flow(row_major=True, columns=count, even_columns=True, align=True)


def _draw_setting(setting: Descriptor, added: Draw[BpyStruct] | None, context: bpy.types.Context, owner: BpyStruct, addon: Addon, layout: bpy.types.UILayout, /) -> None:
    """Draws a value with its added item beside it, or above a curve that needs the width."""
    name, column = setting.prop.identifier, layout.column()
    template = template_of(setting.prop)
    for held in setting.owner_of(context, owner).to_list():
        line = column.row(align=True)
        if template is None:
            line.prop(held, name, text="", index=setting.array_index.default_value(-1))
        if added is not None:
            added(line, context, owner, addon)
        if template is not None:
            template(column, held, name, addon)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Table", "TableRow"]
