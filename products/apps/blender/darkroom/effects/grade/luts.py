"""Color transforms exchanged as files: the ASC CDL grade in the color timing space with corrections read from and written to ASC and transform files, and LUT files applied in their declared colorspace."""

from collections.abc import Callable, Mapping
from enum import auto, Enum
from functools import partial
from pathlib import Path
from typing import Annotated, Final, Literal, override

import bpy
from expression import NOTHING, Ok, Option, option, Some
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.blender.commands.invocations import Open, Save
from rasm.blender.commands.operators import Answer, Call, Done, Operator, Unchanged
from rasm.blender.data.lifecycle.identity import Identity, Key
from rasm.blender.data.rna.descriptors import Value
from rasm.blender.data.rna.enums import choices, enum_choices, EnumItem
from rasm.blender.data.rna.paths import rooted
from rasm.blender.data.rna.properties import Callbacks
from rasm.blender.nodes.interface import Interface, Socket
from rasm.blender.nodes.terms import Expr
from rasm.blender.render.color.luts import FORMATS, reloaded
from rasm.blender.render.color.spaces import ColorSpace
from rasm.blender.render.compositor import color_ops
from rasm.blender.render.compositor.effects import CompositorEffect, CompositorRecord, EffectScale, FromFile, Mix, Prepared, Stage
from rasm.blender.render.compositor.entries import Named
from rasm.blender.render.compositor.inputs import captured, entered, GraphInputs, path_key, value, valued
from rasm.blender.render.compositor.luts import latticed, tabled, TILES
from rasm.blender.render.compositor.workspace import FilePath
from rasm.imaging.color.luts import corrections, cube_split, Lattice, LutFormat, LutOutput, Rational
from rasm.imaging.color.processors import bracketed, converted, processor
from rasm.imaging.files.buffers import located, pixels
from rasm.records.faults import combined, Fault, joined, Outcome, Reason, typed

# --- [TYPES] ----------------------------------------------------------------------------


class Source(Enum):
    """Correction written alone or between scene-linear conversions."""

    CORRECTION = auto()
    SCENE_LINEAR = auto()


# --- [CONSTANTS] ------------------------------------------------------------------------

SLOPE: Final = Socket(key="slope", kind=bpy.types.NodeSocketVector, description="Channel multipliers before offset", default_value=(1.0, 1.0, 1.0), min_value=0.0)
OFFSET: Final = Socket(key="offset", kind=bpy.types.NodeSocketVector, description="Channel values added after slope", default_value=(0.0, 0.0, 0.0))
POWER: Final = Socket(key="power", kind=bpy.types.NodeSocketVector, description="Channel exponents on nonnegative values", default_value=(1.0, 1.0, 1.0), min_value=0.0)
SATURATION: Final = Socket(key="saturation", kind=bpy.types.NodeSocketFloat, description="Mix from CDL luma to graded color", min_value=0.0, default_value=1.0)

# --- [MODELS] ---------------------------------------------------------------------------


class CDL(CompositorRecord, frozen=True, kw_only=True):
    """ASC slope, offset, power, and saturation in the config's color timing space."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Binds the grade's inputs to the node form of OCIO's CDL."""
        return Ok(color_ops.cdl(shell.color, shell.input(SLOPE), shell.input(OFFSET), shell.input(POWER), shell.input(SATURATION)))

    @property
    @override
    def operation_space(self) -> str:
        return PyOpenColorIO.ROLE_COLOR_TIMING


class Imported(Named):
    """ASC correction chosen in the file browser."""

    correction: Annotated[str, bpy.props.EnumProperty(name="Correction", items=())]


class Exported(Named):
    """Correction written in an exact transform format, alone or resolved between scene-linear conversions."""

    format: Annotated[str, bpy.props.EnumProperty(name="Format", items=choices((row.name, f"{row.name} (.{row.extension})", "") for row in LutFormat.writable()))]
    source: Annotated[str, bpy.props.EnumProperty(name="Source", items=enum_choices(Source))]


class Lookup(CompositorRecord, frozen=True, kw_only=True):
    """LUT file applied in its declared colorspace, the operations before its first 3D table sampled on a rational lattice of the stated size, or applied by the CPU render while no size is stated."""

    source: FilePath
    space: ColorSpace = PyOpenColorIO.ROLE_COLOR_PICKING
    lattice: Literal[17, 33, 65] | None = None

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Samples the operations before the file's first 3D table on the stated lattice, then that table and the rest."""
        name = Path(self.source).name

        def built(parts: tuple[PyOpenColorIO.GroupTransform, Option[tuple[Lattice, NDArray[numpy.float32]]]]) -> Outcome[Expr]:
            head, suffix = parts
            entering = (
                option
                .of_optional(self.lattice)
                .filter(lambda _: len(head) > 0)
                .map(lambda size: latticed("prefix", f"{name} Prefix", shell.config, head, Lattice(size=size, shaper=Rational()), shell.color))
                .default_value(Ok(shell.color))
            )
            return entering.bind(lambda held: suffix.map(lambda table: tabled("source", name, *table, held, shell.config)).default_value(Ok(held)))

        return lookup_parts(shell.identity, self, shell.config).bind(built)

    @property
    @override
    def operation_space(self) -> str:
        return self.space

    @property
    @override
    def prepared(self) -> Callable[[Stage], Outcome[Option[Prepared]]]:
        def prepared(stage: Stage) -> Outcome[Option[Prepared]]:
            """Applies the file's operations before its first 3D table to the entering pixels in the LUT's colorspace, Nothing while a lattice samples them or the file holds none."""
            return lookup_parts(stage.identity, self, stage.config).bind(
                lambda parts: (
                    Ok(NOTHING)
                    if self.lattice is not None or not len(parts[0])
                    else pixels(stage.image)
                    .bind(lambda values: bracketed(stage.config, self.space, parts[0]).bind(lambda transform: converted(stage.config, transform, values)))
                    .bind(lambda values: located(values, stage.image))
                    .map(Some)
                )
            )

        return prepared


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CDL]


def cdl_transform(values: Mapping[Key, Value]) -> Outcome[PyOpenColorIO.CDLTransform]:
    """Fresh OCIO CDL operation of the entry's slope, offset, power, and saturation."""
    return combined(
        lambda slope, offset, power, sat: PyOpenColorIO.CDLTransform(slope=list(slope), offset=list(offset), power=list(power), sat=sat),
        value(values, tuple[float, float, float], SLOPE),
        value(values, tuple[float, float, float], OFFSET),
        value(values, tuple[float, float, float], POWER),
        value(values, float, SATURATION),
    )


def named_corrections(identity: Identity, operator: Imported, _context: bpy.types.Context | None) -> tuple[EnumItem, ...]:
    """ASC correction rows in file order, each value fixed to its file position."""
    found = typed(str, operator, getattr(operator, "filepath", None)).bind(lambda path: reloaded(identity, path, PyOpenColorIO.GetCurrentConfig())).bind(lambda resolved: corrections(Path(resolved)))
    return choices((str(position), name.default_value(str(position + 1)), "", "NONE", position) for rows in found.to_option().to_list() for position, (name, _) in enumerate(rows))


def import_cdl(call: Call[Imported]) -> Outcome[Answer]:
    """Read an ASC correction into the entry, keeping its blend and masks."""
    path, properties = str(call.paths[0]), call.properties

    def chosen(found: tuple[tuple[Option[str], PyOpenColorIO.CDLTransform], ...]) -> Outcome[PyOpenColorIO.CDLTransform]:
        return option.of_optional(next((correction for position, (_, correction) in enumerate(found) if str(position) == properties.correction), None)).to_result_with(
            partial(Fault.of, Reason.ABSENT, path, member=properties.correction)
        )

    entry = rooted(bpy.types.Scene, call.context).bind(lambda scene: cdl.named(call.identity, scene, properties.name))
    return joined(
        lambda correction, entry: entered(
            call.identity, entry, {SLOPE.key: tuple(correction.getSlope()), OFFSET.key: tuple(correction.getOffset()), POWER.key: tuple(correction.getPower()), SATURATION.key: correction.getSat()}
        ),
        reloaded(call.identity, path, PyOpenColorIO.GetCurrentConfig()).bind(lambda resolved: corrections(Path(resolved))).bind(chosen),
        entry,
    ).map(lambda changed: Done() if changed else Unchanged(reason=f"{properties.name} holds the chosen correction"))


def export_cdl(call: Call[Exported]) -> Outcome[Answer]:
    """Write the entry's correction in the chosen format under its entry name."""
    properties = call.properties

    def operations(held: PyOpenColorIO.CDLTransform) -> Outcome[PyOpenColorIO.GroupTransform]:
        match Source[properties.source]:
            case Source.SCENE_LINEAR:
                config = PyOpenColorIO.GetCurrentConfig()
                return bracketed(config, PyOpenColorIO.ROLE_COLOR_TIMING, held).bind(partial(processor, config)).map(PyOpenColorIO.Processor.createGroupTransform)
            case Source.CORRECTION:
                held.getFormatMetadata().setID(properties.name)
                return Ok(PyOpenColorIO.GroupTransform([held]))

    return (
        rooted(bpy.types.Scene, call.context)
        .bind(lambda scene: cdl.named(call.identity, scene, properties.name))
        .bind(lambda entry: captured(call.identity, entry))
        .map(valued)
        .bind(cdl_transform)
        .bind(operations)
        .bind(lambda built: LutOutput(format=FORMATS[properties.format]).written({call.paths[0]: built}))
        .map(Done.wrote)
    )


# --- [LOOKUPS]


def lookup_parts(identity: Identity, record: Lookup, config: PyOpenColorIO.Config) -> Outcome[tuple[PyOpenColorIO.GroupTransform, Option[tuple[Lattice, NDArray[numpy.float32]]]]]:
    """Splits the reloaded file into the operations before its first 3D table and that table on its own lattice."""
    return reloaded(identity, record.source, config).bind(lambda path: cube_split(config, PyOpenColorIO.FileTransform(src=path, interpolation=PyOpenColorIO.INTERP_BEST)))


def lookup_reload(call: Call[Named]) -> Outcome[Answer]:
    """Rebuild the entry from its LUT file."""
    return (
        rooted(bpy.types.Scene, call.context)
        .bind(lambda scene: lookup.named(call.identity, scene, call.properties.name).bind(lambda entry: lookup.revised(call.identity, scene, entry, Ok)))
        .map(lambda changed: Done() if changed else Unchanged(reason=f"{call.properties.name} matches its reloaded file"))
    )


# --- [COMPOSITION] ----------------------------------------------------------------------

cdl: Final = CompositorEffect(
    CDL,
    mix=Mix.STRAIGHT,
    interface=Interface(inputs=(SLOPE, OFFSET, POWER, SATURATION)),
    pointwise=True,
    scale=EffectScale.BROAD,
    synonyms=("cdl", "asc cdl", "slope offset power", "color decision list", "ccc", "cc", "color timing", "saturation", "sop"),
    main=path_key(SATURATION),
    usual=(0.0, 2.0),
    registers=(
        Operator(
            form=Imported,
            run=import_cdl,
            invoke=Some(Open[Imported](extensions=lambda _properties: LutFormat.readable_suffixes())),
            callbacks=Some(lambda identity: {"correction": Callbacks[Imported](items=partial(named_corrections, identity))}),
        ),
        Operator(form=Exported, run=export_cdl, invoke=Some(Save[Exported](extensions=lambda properties: (f".{FORMATS[properties.format].extension}",))), options=frozenset()),
    ),
)
lookup: Final = CompositorEffect(
    Lookup,
    mix=Mix.STRAIGHT,
    pointwise=True,
    scale=EffectScale.BROAD,
    synonyms=("lut", "lookup", "3d lut", "cube", "clf", "ctf", "color lookup", "film lut", "show lut", "transform"),
    source=FromFile(extensions=LutFormat.readable_suffixes, of=lambda path: Lookup(source=path)),
    registers=(TILES, Operator(form=Named, run=lookup_reload)),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CDL", "Lookup", "cdl", "lookup"]
