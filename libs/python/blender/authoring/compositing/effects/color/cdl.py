"""ASC Color Decision List corrections, with their files."""

from functools import partial
from itertools import batched
from pathlib import Path
from typing import Annotated, Final, override, Self

import bpy
from expression import Ok, Option, option
import msgspec
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.operators.files import OpenFiles, SaveFile
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.settings.definitions import PropertyCallbacks
from rasm.compositing.color import transforms
from rasm.compositing.color.baking import CorrectionFile
from rasm.compositing.color.luts import reloaded
from rasm.compositing.effects.entries import Named
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.datablocks.rna.enums import enum_items, EnumItem
from rasm.datablocks.rna.structs import context_member
from rasm.image_data.color import ColorspaceName
from rasm.nodes.expressions.values import Expr, Input
from rasm.nodes.interfaces.sockets import Fixed
from rasm.rasters.color.processors import bracketed, processor
from rasm.rasters.files.luts import corrections
from rasm.records.faults import combined, Fault, Outcome, Reason, typed
from rasm.records.fields import NonNegative

# --- [TYPES] ----------------------------------------------------------------------------


class CDL(CompositorRecord, frozen=True, kw_only=True):
    """Slope, offset, power and saturation as exchanged between set, dailies and grading."""

    slope: Annotated[Input[tuple[float, float, float]], msgspec.Meta(ge=0.0, description="Factor of red, green and blue", extra={"usual": (0.5, 2.0)})] = (1.0, 1.0, 1.0)
    offset: Annotated[Input[tuple[float, float, float]], msgspec.Meta(description="Value added to red, green and blue after the slope", extra={"usual": (-0.2, 0.2)})] = (0.0, 0.0, 0.0)
    power: Annotated[Input[tuple[float, float, float]], msgspec.Meta(ge=0.0, description="Power of red, green and blue after the offset", extra={"usual": (0.5, 2.0)})] = (1.0, 1.0, 1.0)
    saturation: Annotated[Input[NonNegative], msgspec.Meta(description="Color intensity, gray at 0 and unchanged at 1", extra={"usual": (0.0, 2.0)})] = 1.0
    space: Annotated[ColorspaceName, Fixed] = PyOpenColorIO.ROLE_COLOR_TIMING

    @classmethod
    def of(cls, correction: PyOpenColorIO.CDLTransform, space: str, /) -> Self:
        """Takes the values of a correction made in a colorspace."""
        slope, offset, power = ((red, green, blue) for red, green, blue in batched(correction.getSOP(), 3, strict=True))
        return cls(slope=slope, offset=offset, power=power, saturation=correction.getSat(), space=space)

    @property
    def correction(self) -> PyOpenColorIO.CDLTransform:
        """The same values as a transform of OpenColorIO."""
        return PyOpenColorIO.CDLTransform(slope=self.slope, offset=self.offset, power=self.power, sat=self.saturation)

    @property
    @override
    def operation_space(self) -> str:
        return self.space

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        return Ok(transforms.cdl(inputs.color, self.slope, self.offset, self.power, self.saturation))


class Imported(Named):
    """ASC correction chosen in the file browser."""

    correction: Annotated[str, bpy.props.EnumProperty(name="Correction", items=())]


class Exported(CorrectionFile):
    """Correction written to a file, alone or between its conversions."""

    name: Annotated[str, bpy.props.StringProperty(name="Entry", description="Compositor entry name")]
    convert: Annotated[
        bool, bpy.props.BoolProperty(name="Include Colorspaces", description="Write the conversions from scene linear and back as well, for programs that apply the file to scene-linear pictures")
    ]


# --- [OPERATIONS] -----------------------------------------------------------------------


def _corrections(addon: Addon, path: str) -> Outcome[tuple[tuple[Option[str], PyOpenColorIO.CDLTransform], ...]]:
    return reloaded(addon, path, PyOpenColorIO.GetCurrentConfig()).bind(lambda resolved: corrections(Path(resolved)))


def _offered(addon: Addon, operator: Imported, _context: bpy.types.Context | None) -> tuple[EnumItem, ...]:
    """Corrections of the file under the pointer in the browser, by their position."""
    found = typed(str, operator, getattr(operator, "filepath", None)).bind(partial(_corrections, addon))
    return enum_items((str(position), name.default_value(str(position + 1)), "", "NONE", position) for rows in found.to_option().to_list() for position, (name, _) in enumerate(rows))


def import_cdl(call: Call[Imported]) -> Outcome[OperatorResult]:
    """Read a correction from a file into this effect."""
    path, properties = str(call.paths[0]), call.properties

    def chosen(found: tuple[tuple[Option[str], PyOpenColorIO.CDLTransform], ...]) -> Outcome[PyOpenColorIO.CDLTransform]:
        held = next((correction for position, (_, correction) in enumerate(found) if str(position) == properties.correction), None)
        return option.of_optional(held).to_result_with(partial(Fault.of, Reason.ABSENT, path, member=properties.correction))

    def written(scene: bpy.types.Scene, correction: PyOpenColorIO.CDLTransform) -> Outcome[bool]:
        return cdl.named(call.addon, scene, properties.name).bind(lambda entry: cdl.revised(call.addon, scene, entry, lambda held: Ok(CDL.of(correction, held.space))))

    return (
        combined(context_member(call.context, bpy.types.Scene), _corrections(call.addon, path).bind(chosen))
        .bind(written)
        .map(lambda changed: Finished() if changed else Cancelled(reason=f"{properties.name} already holds this correction"))
    )


def export_cdl(call: Call[Exported]) -> Outcome[OperatorResult]:
    """Write this correction to a file."""
    properties, config = call.properties, PyOpenColorIO.GetCurrentConfig()

    def operations(held: CDL) -> Outcome[PyOpenColorIO.GroupTransform]:
        correction = held.correction
        correction.getFormatMetadata().setID(properties.name)
        return (
            bracketed(config, held.space, correction).bind(partial(processor, config)).map(PyOpenColorIO.Processor.createGroupTransform)
            if properties.convert
            else Ok(PyOpenColorIO.GroupTransform([correction]))
        )

    return (
        context_member(call.context, bpy.types.Scene)
        .bind(lambda scene: cdl.named(call.addon, scene, properties.name))
        .bind(lambda entry: cdl.read(call.addon, entry))
        .bind(lambda held: operations(held.record))
        .bind(lambda built: CorrectionFile.output(properties).written({call.paths[0]: built}))
        .map(Finished.wrote)
    )


# --- [COMPOSITION] ----------------------------------------------------------------------

cdl: Final = CompositorEffect(
    CDL,
    mix=Mix.STRAIGHT,
    pointwise=True,
    synonyms=("cdl", "asc cdl", "slope offset power", "sop", "color decision list", "ccc", "cc", "color timing", "dailies"),
    main=(CDL.saturation,),
    registers=(
        Operator(
            form=Imported,
            run=import_cdl,
            label="Import CDL",
            invoke=OpenFiles[Imported](extensions=lambda _properties: (".cdl", ".ccc", ".cc")),
            callbacks=lambda addon: {"correction": PropertyCallbacks[Imported](items=partial(_offered, addon))},
        ),
        Operator(form=Exported, run=export_cdl, label="Export CDL", invoke=SaveFile[Exported](extensions=CorrectionFile.extensions), options=frozenset()),
    ),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CDL", "cdl"]
