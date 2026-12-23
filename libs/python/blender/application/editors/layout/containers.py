"""Compose native row, column, split, and grid layouts."""

from functools import reduce

import bpy

from rasm.editors.layout.rows import LayoutContainer

# --- [OPERATIONS] -----------------------------------------------------------------------


def nested(*containers: LayoutContainer) -> LayoutContainer:
    """Composes native sub-layouts from outermost to innermost."""
    return lambda layout: reduce(lambda parent, child: child(parent), containers, layout)


def split(layout: bpy.types.UILayout) -> tuple[bpy.types.UILayout, bpy.types.UILayout]:
    """Places label and value cells at the layout's split factor beside the decorator cell it reserves."""
    line = layout.row(align=True)
    halves = line.split(factor=layout.property_split_factor, align=True)
    names, values = halves.column(align=True), halves.row(align=True)
    values.use_property_split = False
    values.use_property_decorate = False
    if layout.use_property_decorate:
        line.label(text="", icon="BLANK1")
    return names, values


def gridded(text: str, layout: bpy.types.UILayout, *, text_ctxt: str = "") -> bpy.types.UILayout:
    """Places text in the label cell, returning the value cell, the container of a layout function that draws no label of its own."""
    names, values = split(layout)
    names.alignment = "RIGHT"
    names.label(text=text, text_ctxt=text_ctxt)
    return values


def aligned(layout: bpy.types.UILayout) -> bpy.types.UILayout:
    """Opens a row of aligned buttons."""
    return layout.row(align=True)


def grouped(layout: bpy.types.UILayout) -> bpy.types.UILayout:
    """Opens aligned buttons under a line separator, one group apart from the rows above, in as many columns as the region width fits whole."""
    layout.separator(type="LINE")
    return layout.grid_flow(row_major=True, even_columns=True, align=True)


def even(layout: bpy.types.UILayout) -> bpy.types.UILayout:
    """Opens a grid of even columns filled row by row, each property drawing its own label in its cell."""
    grid = layout.grid_flow(row_major=True, even_columns=True)
    grid.use_property_split = False
    return grid


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["aligned", "even", "gridded", "grouped", "nested", "split"]
