"""Color transforms exchanged as files: the ASC CDL grade in the color timing space with corrections read from and written to ASC and transform files, and LUT files applied in their declared colorspace."""

from collections.abc import Mapping
from enum import auto, Enum
from functools import partial
from itertools import batched
from pathlib import Path
from typing import Annotated, Final, Literal, override

import bpy
from expression import NOTHING, Ok, Option, option, Some
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
from rasm.image_data.color.views import ColorSpace

from rasm.addons.commands.calls import Call
from rasm.addons.commands.file_browser import Open, Save
from rasm.addons.commands.operators import Operator
from rasm.addons.commands.results import Answer, Done, Unchanged
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.forms import Callbacks
from rasm.compositing.color import transforms
from rasm.compositing.color.luts import latticed, tabled, TILES
from rasm.compositing.effects.entries import Named
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.inputs import captured, entered, path_key, value, valued
from rasm.compositing.effects.installation import CompositorEffect, FromFile
from rasm.compositing.effects.records import CompositorRecord, Mix, Prepared, Stage, StagedEffect
from rasm.datablocks.rna.enums import enum_items, EnumItem
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.values import Value
from rasm.nodes.expressions.terms import Expr
from rasm.nodes.interfaces.declarations import Interface
from rasm.nodes.interfaces.ports import Fixed, Socket
from rasm.rasters.color.lattices import cube_split, Lattice, Rational
from rasm.rasters.color.processors import bracketed, converted, processor
from rasm.rasters.files.buffers import located, pixels
from rasm.rasters.files.luts import corrections, LutFormat
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason, typed
from rasm.records.fields import Identifier
from rasm.render_sessions.calibration.lut_cache import reloaded
from rasm.render_sessions.calibration.luts import extension, Writing
from rasm.render_sessions.editors.fields import FilePath

# --- [VALUES] ---------------------------------------------------------------------------

NEUTRAL_CDL: Final = PyOpenColorIO.CDLTransform()
SOP: Final = tuple(
    Socket(key=key, kind=bpy.types.NodeSocketVector, description=description, default_value=values, min_value=minimum)
    for (key, description, minimum), values in zip(
        (("slope", "Channel multipliers before offset", 0.0), ("offset", "Channel values added after slope", None), ("power", "Channel exponents on nonnegative values", 0.0)),
        batched(NEUTRAL_CDL.getSOP(), 3, strict=True),
        strict=True,
    )
)
SATURATION: Final = Socket(key="saturation", kind=bpy.types.NodeSocketFloat, description="Mix from CDL luma to graded color", min_value=0.0, default_value=NEUTRAL_CDL.getSat())

# --- [TYPES] ----------------------------------------------------------------------------


class Source(Enum):
    """Correction written alone or between scene-linear conversions."""

    CORRECTION = auto()
    SCENE_LINEAR = auto()


class CDL(CompositorRecord, frozen=True, kw_only=True):
    """ASC slope, offset, power, and saturation in the config's color timing space."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        slope, offset, power = map(shell.input, SOP)
        return Ok(transforms.cdl(shell.color, slope, offset, power, shell.input(SATURATION)))

    @property
    @override
    def operation_space(self) -> str:
        return PyOpenColorIO.ROLE_COLOR_TIMING


class Imported(Named):
    """ASC correction chosen in the file browser."""

    correction: Annotated[str, bpy.props.EnumProperty(name="Correction", items=())]


class Exported(Writing):
    """Correction written in an exact transform format, alone or resolved between scene-linear conversions."""

    name: Annotated[str, bpy.props.StringProperty(name="Entry", description="Compositor entry name")]
    source: Annotated[str, bpy.props.EnumProperty(name="Source", items=enum_items(Source))]


class Lookup(StagedEffect, frozen=True, kw_only=True):
    """LUT file applied in its declared colorspace, the operations before its first 3D table sampled on a rational lattice of the stated size, or applied by the CPU render while no size is stated."""

    source: FilePath
    space: Annotated[ColorSpace, Fixed] = PyOpenColorIO.ROLE_COLOR_PICKING
    lattice: Annotated[Literal[17, 33, 65] | None, Fixed] = None

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Samples the operations before the file's first 3D table on the stated lattice, then that table and the rest."""
        name, size = Path(self.source).name, self.lattice

        def built(parts: tuple[PyOpenColorIO.GroupTransform, Option[tuple[Lattice, NDArray[numpy.float32]]]]) -> Outcome[Expr]:
            head, suffix = parts
            entering = latticed("prefix", f"{name} Prefix", shell.config, head, Lattice(size=size, shaper=Rational()), shell.color) if size is not None and len(head) else Ok(shell.color)
            return entering.bind(lambda image: suffix.map(lambda table: tabled("source", name, *table, image, shell.config)).default_value(Ok(image)))

        return lookup_parts(shell.identity, self, shell.config).bind(built)

    @property
    @override
    def operation_space(self) -> str:
        return self.space

    @override
    def prepare(self, stage: Stage) -> Outcome[Option[Prepared]]:
        """Applies the file's operations before its first 3D table to the entering pixels in the LUT's colorspace, Nothing while a lattice samples them or the file holds none."""
        if self.lattice is not None:
            return Ok(NOTHING)

        def prepared(head: PyOpenColorIO.GroupTransform) -> Outcome[Option[Prepared]]:
            return (
                pixels(stage.image)
                .bind(lambda values: bracketed(stage.config, self.space, head).bind(lambda transform: converted(stage.config, transform, values)))
                .bind(lambda values: located(values, stage.image))
                .map(Some)
            )

        return lookup_parts(stage.identity, self, stage.config).bind(lambda parts: prepared(parts[0]) if len(parts[0]) else Ok(NOTHING))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CDL]


def _file_corrections(identity: Identity, path: str) -> Outcome[tuple[tuple[Option[str], PyOpenColorIO.CDLTransform], ...]]:
    """Reads the reloaded ASC correction list in file order."""
    return reloaded(identity, path, PyOpenColorIO.GetCurrentConfig()).bind(lambda resolved: corrections(Path(resolved)))


def named_corrections(identity: Identity, operator: Imported, _context: bpy.types.Context | None) -> tuple[EnumItem, ...]:
    """ASC correction rows in file order, each value fixed to its file position."""
    found = typed(str, operator, getattr(operator, "filepath", None)).bind(partial(_file_corrections, identity))
    return enum_items((str(position), name.default_value(str(position + 1)), "", "NONE", position) for rows in found.to_option().to_list() for position, (name, _) in enumerate(rows))


def import_cdl(call: Call[Imported]) -> Outcome[Answer]:
    """Read an ASC correction into the entry, keeping its blend and masks."""
    path, properties = str(call.paths[0]), call.properties

    def chosen(found: tuple[tuple[Option[str], PyOpenColorIO.CDLTransform], ...]) -> Outcome[PyOpenColorIO.CDLTransform]:
        return option.of_optional(next((correction for position, (_, correction) in enumerate(found) if str(position) == properties.correction), None)).to_result_with(
            partial(Fault.of, Reason.ABSENT, path, member=properties.correction)
        )

    entry = context_member(call.context, bpy.types.Scene).bind(lambda scene: cdl.named(call.identity, scene, properties.name))
    return (
        combined(_file_corrections(call.identity, path).bind(chosen), entry)
        .bind(
            lambda correction, entry: entered(
                call.identity, entry, {socket.key: rgb for socket, rgb in zip(SOP, batched(correction.getSOP(), 3, strict=True), strict=True)} | {SATURATION.key: correction.getSat()}
            )
        )
        .map(lambda changed: Done() if changed else Unchanged(reason=f"{properties.name} holds the chosen correction"))
    )


def export_cdl(call: Call[Exported]) -> Outcome[Answer]:
    """Write the entry's correction in the chosen format under its entry name."""
    properties = call.properties

    def operations(held: PyOpenColorIO.CDLTransform) -> Outcome[PyOpenColorIO.GroupTransform]:
        held.getFormatMetadata().setID(properties.name)
        match Source[properties.source]:
            case Source.SCENE_LINEAR:
                config = PyOpenColorIO.GetCurrentConfig()
                return bracketed(config, PyOpenColorIO.ROLE_COLOR_TIMING, held).bind(partial(processor, config)).map(PyOpenColorIO.Processor.createGroupTransform)
            case Source.CORRECTION:
                return Ok(PyOpenColorIO.GroupTransform([held]))

    return (
        context_member(call.context, bpy.types.Scene)
        .bind(lambda scene: cdl.named(call.identity, scene, properties.name))
        .bind(lambda entry: captured(call.identity, entry))
        .map(valued)
        .bind(cdl_transform)
        .bind(operations)
        .bind(lambda built: properties.writer.written({call.paths[0]: built}))
        .map(Done.wrote)
    )


def cdl_transform(values: Mapping[Identifier, Value]) -> Outcome[PyOpenColorIO.CDLTransform]:
    """Fresh OCIO CDL operation of the entry's slope, offset, power, and saturation."""

    def correction(sop: tuple[tuple[float, float, float], ...], saturation: float) -> PyOpenColorIO.CDLTransform:
        slope, offset, power = sop
        return PyOpenColorIO.CDLTransform(slope=slope, offset=offset, power=power, sat=saturation)

    return combined(accumulated(value(values, tuple[float, float, float], socket) for socket in SOP), value(values, float, SATURATION)).map(correction)


# --- [LOOKUPS]


def lookup_parts(identity: Identity, record: Lookup, config: PyOpenColorIO.Config) -> Outcome[tuple[PyOpenColorIO.GroupTransform, Option[tuple[Lattice, NDArray[numpy.float32]]]]]:
    """Splits the reloaded file into the operations before its first 3D table and that table on its own lattice."""
    return reloaded(identity, record.source, config).bind(lambda path: cube_split(config, PyOpenColorIO.FileTransform(src=path, interpolation=PyOpenColorIO.INTERP_BEST)))


def lookup_reload(call: Call[Named]) -> Outcome[Answer]:
    """Rebuild the entry from its LUT file."""
    return (
        context_member(call.context, bpy.types.Scene)
        .bind(lambda scene: lookup.named(call.identity, scene, call.properties.name).bind(lambda entry: lookup.revised(call.identity, scene, entry, Ok)))
        .map(lambda changed: Done() if changed else Unchanged(reason=f"{call.properties.name} matches its reloaded file"))
    )


# --- [COMPOSITION] ----------------------------------------------------------------------

cdl: Final = CompositorEffect(
    CDL,
    mix=Mix.STRAIGHT,
    interface=Interface(inputs=(*SOP, SATURATION)),
    pointwise=True,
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
        Operator(form=Exported, run=export_cdl, invoke=Some(Save[Exported](extensions=extension)), options=frozenset()),
    ),
)
lookup: Final = CompositorEffect(
    Lookup,
    mix=Mix.STRAIGHT,
    pointwise=True,
    synonyms=("lut", "lookup", "3d lut", "cube", "clf", "ctf", "color lookup", "film lut", "show lut", "transform"),
    source=FromFile(extensions=LutFormat.readable_suffixes, of=lambda path: Lookup(source=path)),
    registers=(TILES, Operator(form=Named, run=lookup_reload)),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CDL", "Lookup", "cdl", "lookup"]
