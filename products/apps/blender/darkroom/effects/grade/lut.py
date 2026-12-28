"""Look-up tables read from files."""

from functools import partial
from pathlib import Path
from typing import Annotated, Final, override

import bpy
from expression import Ok
import msgspec
import PyOpenColorIO

from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.compositing.color.luts import TILES
from rasm.compositing.color.transform_nodes import transform_nodes
from rasm.compositing.color.transforms import converted_color
from rasm.compositing.effects.entries import Named
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.installation import CompositorEffect, FromFile
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.compositing.luts.files import reloaded
from rasm.compositing.panels.fields import FilePath
from rasm.datablocks.rna.structs import context_member
from rasm.image_data.color.management import ColorspaceName
from rasm.nodes.expressions.values import Expr
from rasm.nodes.interfaces.sockets import Fixed
from rasm.rasters.files.luts import LutFormat
from rasm.records.faults import Outcome

# --- [TYPES] ----------------------------------------------------------------------------


class LUT(CompositorRecord, frozen=True, kw_only=True):
    """Applies a look-up table or transform file, as a camera or grading program delivers it."""

    file: FilePath
    input_space: Annotated[ColorspaceName, Fixed, msgspec.Meta(description="Colorspace the file expects")] = PyOpenColorIO.ROLE_COLOR_PICKING
    output_space: Annotated[ColorspaceName, Fixed, msgspec.Meta(description="Colorspace the file returns")] = PyOpenColorIO.ROLE_COLOR_PICKING

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Converts scene light to the input space, runs every operation of the file in nodes, and converts the output space back."""
        config, working = inputs.config, PyOpenColorIO.ROLE_SCENE_LINEAR

        def applied(path: str, entering: Expr) -> Outcome[Expr]:
            return transform_nodes("file", Path(self.file).name, config, PyOpenColorIO.FileTransform(src=path, interpolation=PyOpenColorIO.INTERP_BEST), entering)

        return reloaded(inputs.addon, self.file, config).bind(
            lambda path: (
                converted_color("entering", config, working, self.input_space, inputs.color).bind(partial(applied, path)).bind(partial(converted_color, "leaving", config, self.output_space, working))
            )
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def reload_lut(call: Call[Named]) -> Outcome[OperatorResult]:
    """Read the file of this effect again."""
    return (
        context_member(call.context, bpy.types.Scene)
        .bind(lambda scene: lut.named(call.addon, scene, call.properties.name).bind(lambda entry: lut.revised(call.addon, scene, entry, Ok)))
        .map(lambda changed: Finished() if changed else Cancelled(reason=f"The file of {call.properties.name} has not changed"))
    )


# --- [COMPOSITION] ----------------------------------------------------------------------

lut: Final = CompositorEffect(
    LUT,
    mix=Mix.STRAIGHT,
    pointwise=True,
    synonyms=("lut", "lookup table", "3d lut", "cube", "clf", "ctf", "color lookup", "film lut", "show lut", "transform"),
    source=FromFile(extensions=LutFormat.readable_suffixes, of=lambda path: LUT(file=path)),
    registers=(TILES, Operator(form=Named, run=reload_lut, label="Reload LUT", icon="FILE_REFRESH")),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LUT", "lut"]
