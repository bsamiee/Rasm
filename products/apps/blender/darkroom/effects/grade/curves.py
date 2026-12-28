"""RGB and HSY grading curves of OCIO's linear curve grades, sampled into compositor curve tables beside native curve editors whose knots the entry takes back, with knots inserted from covered frames."""

from bisect import bisect_left
from collections.abc import Callable, Mapping
from functools import partial
from itertools import chain, groupby
from typing import Annotated, ClassVar, Final, override

import bpy
from expression import Error, NOTHING, Option, option, Some
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.compositing.color.luts import curved
from rasm.compositing.color.transforms import hsy, logarithmic
from rasm.compositing.effects.entries import Named
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.inputs import grouped
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.compositing.panels.viewers import READ
from rasm.datablocks.ids.ownership import OwnershipTag
from rasm.datablocks.rna.structs import context_member
from rasm.nodes.controls.curves import CurveAxes, CurvePoints, Points
from rasm.nodes.expressions.terms import Expr, math, rgba, Scalar
from rasm.nodes.interfaces.ports import Fixed
from rasm.nodes.interfaces.records import item_key
from rasm.nodes.trees.ownership import OwnedNodes
from rasm.rasters.analysis.metering import Samples
from rasm.rasters.color.processors import converted, lin_to_log, luma
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import accumulated, combined, Fault, Faults, Outcome, Reason
from rasm.records.fields import Identifier

# --- [VALUES] ---------------------------------------------------------------------------

NEUTRAL_RGB: Final = PyOpenColorIO.GradingRGBCurve(PyOpenColorIO.GRADING_LIN)
NEUTRAL_HUE: Final = PyOpenColorIO.GradingHueCurve(PyOpenColorIO.GRADING_LIN)
NEUTRAL_KNOTS: Final = tuple(NEUTRAL_RGB.master.getControlPoints())
STOPS: Final = (NEUTRAL_KNOTS[0].x, NEUTRAL_KNOTS[-1].x)

# --- [TYPES] ----------------------------------------------------------------------------

type Knots = tuple[Knot, ...]


class Knot(msgspec.Struct, frozen=True, kw_only=True, array_like=True):
    """Curve point."""

    x: float
    y: float


class Curve(msgspec.Struct, frozen=True, kw_only=True):
    """Knot curve of a grade under the name of its OCIO curve: its input and output bounds, its most knots, and the native editor holding it in the editor's own axes."""

    key: Identifier
    inputs: tuple[float, float]
    outputs: tuple[float, float]
    knots: int
    node: type[bpy.types.Node] = bpy.types.ShaderNodeFloatCurve
    axes: CurveAxes = CurveAxes()
    view: Option[tuple[float, float, float, float]] = NOTHING
    hue: PyOpenColorIO.HueCurveType | None = None

    def holds(self, knots: Knots) -> bool:
        """Whether knots count from two to the most, each inside the bounds at a distinct input."""
        (low, high), (bottom, top) = self.inputs, self.outputs
        return 2 <= len(knots) <= self.knots and len({knot.x for knot in knots}) == len(knots) and all(low <= knot.x <= high and bottom <= knot.y <= top for knot in knots)

    def spline(self, knots: Knots) -> PyOpenColorIO.GradingBSplineCurve:
        """Native spline of knots, typed as the hue grade's curve of the row where it names one."""
        points = [coordinate for knot in knots for coordinate in (knot.x, knot.y)]
        return PyOpenColorIO.GradingBSplineCurve(points) if self.hue is None else PyOpenColorIO.GradingBSplineCurve(points, self.hue)


class CurveGrade(CompositorRecord, frozen=True, kw_only=True):
    """Knot curves of one OCIO linear curve grade, one per row, refused at decode outside their rows' bounds or when OCIO rejects the grade."""

    rows: ClassVar[tuple[Curve, ...]]
    curves: Annotated[tuple[Knots, ...], Fixed]

    def __post_init__(self) -> None:
        """Refuses curves outside their rows' bounds, then a grade OCIO refuses."""
        if len(self.curves) != len(self.rows) or not all(map(Curve.holds, self.rows, self.curves)):
            raise ValueError(f"{len(self.rows)} curves required, each 2 to {self.rows[0].knots} knots at distinct inputs inside its bounds")
        try:
            self.values.validate()
        except PyOpenColorIO.Exception as error:
            raise ValueError(error) from error

    @property
    def splines(self) -> tuple[PyOpenColorIO.GradingBSplineCurve, ...]:
        """Spline of each curve in row order."""
        return tuple(map(Curve.spline, self.rows, self.curves))

    @property
    def values(self) -> PyOpenColorIO.GradingRGBCurve | PyOpenColorIO.GradingHueCurve:
        """Native curve values of the grade."""
        raise NotImplementedError

    @staticmethod
    def alone(curve: PyOpenColorIO.GradingBSplineCurve) -> PyOpenColorIO.Transform:
        """Native transform that evaluates one spline."""
        raise NotImplementedError

    def graded(self, shell: GraphInputs, held: Mapping[Identifier, Points]) -> Outcome[Expr]:
        """Lowers sampled splines into the grade's color operation."""
        raise NotImplementedError

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        return tables(self).bind(partial(self.graded, shell)).map(lambda result: result.keeping(*editors(self)))


class Curves(CurveGrade, frozen=True, kw_only=True):
    """Maps RGB channels, then all channels, on OCIO's scene-linear stop axis."""

    rows: ClassVar[tuple[Curve, ...]] = tuple(Curve(key=key, inputs=STOPS, outputs=STOPS, knots=15, node=bpy.types.CompositorNodeCurveRGB) for key in ("red", "green", "blue", "master"))
    curves: Annotated[tuple[Knots, ...], Fixed] = msgspec.convert(tuple(tuple(getattr(NEUTRAL_RGB, row.key).getControlPoints()) for row in rows), tuple[Knots, ...], from_attributes=True)

    @property
    @override
    def values(self) -> PyOpenColorIO.GradingRGBCurve:
        """Channel splines, then the master spline."""
        return PyOpenColorIO.GradingRGBCurve(*self.splines)

    @property
    def grade(self) -> PyOpenColorIO.Transform:
        """Native linear RGB curve grade."""
        return PyOpenColorIO.GradingRGBCurveTransform(values=self.values, style=PyOpenColorIO.GRADING_LIN)

    @staticmethod
    @override
    def alone(curve: PyOpenColorIO.GradingBSplineCurve) -> PyOpenColorIO.Transform:
        """Master-only RGB curve grade on the stop axis itself."""
        operation = PyOpenColorIO.GradingRGBCurveTransform(values=PyOpenColorIO.GradingRGBCurve(master=curve), style=PyOpenColorIO.GRADING_LIN)
        operation.setBypassLinToLog(True)
        return operation

    def located(self, config: PyOpenColorIO.Config, mean: NDArray[numpy.float32], held: Mapping[Identifier, Points]) -> Outcome[dict[Identifier, float]]:
        """Channel inputs at the mean's stops, the master input at the stops of the channel-graded mean's luminance."""
        *channels, master = (row.key for row in self.rows)
        log, raw = lin_to_log(), PyOpenColorIO.Config()

        def solved(entering: NDArray[numpy.float32], weights: NDArray[numpy.float64]) -> Outcome[dict[Identifier, float]]:
            graded = numpy.asarray([read_table(held[name], float(level)) for name, level in zip(channels, entering)], dtype=numpy.float32)
            return (
                converted(raw, PyOpenColorIO.GroupTransform([log], direction=PyOpenColorIO.TRANSFORM_DIR_INVERSE), graded)
                .bind(lambda linear: converted(raw, log, numpy.full(3, float(linear @ weights), dtype=numpy.float32)))
                .map(lambda stops: dict(zip(channels, map(float, entering))) | {master: float(stops[0])})
            )

        return combined(converted(raw, log, mean), luma(config)).bind(solved)

    @override
    def graded(self, shell: GraphInputs, held: Mapping[Identifier, Points]) -> Outcome[Expr]:
        """Applies channel tables, then the master table, on the stop axis."""
        low, high = STOPS
        flat: Points = ((low, low), (high, high))

        def table(key: Identifier, image: Expr, maps: tuple[Points, Points, Points, Points]) -> Expr:
            return Expr(
                kind=bpy.types.CompositorNodeCurveRGB,
                inputs=(("Image", image),),
                content=Some(CurvePoints(maps=maps, clip=(low, low, high, high), tone="STANDARD")),
                socket="Image",
                socket_type=bpy.types.NodeSocketColor,
            ).keyed(key)

        red, green, blue, master = (held[row.key] for row in self.rows)
        return logarithmic(PyOpenColorIO.TRANSFORM_DIR_FORWARD, shell.color).bind(
            lambda logged: logarithmic(PyOpenColorIO.TRANSFORM_DIR_INVERSE, table("master_table", table("channel_table", logged, (red, green, blue, flat)), (flat, flat, flat, master)))
        )


class HueCurves(CurveGrade, frozen=True, kw_only=True):
    """Maps hue, saturation, and luma through OCIO's scene-linear HSY grade."""

    rows: ClassVar[tuple[Curve, ...]] = tuple(
        Curve(
            key=kind.name.lower(),
            inputs=inputs,
            outputs=outputs,
            knots=8,
            node=bpy.types.ShaderNodeFloatCurve if axes is None else bpy.types.CompositorNodeHueCorrect,
            axes=CurveAxes() if axes is None else axes,
            view=Some((0.0, 0.0, 1.0, 1.0)) if kind == PyOpenColorIO.HUE_HUE else NOTHING,
            hue=kind,
        )
        for kind, inputs, outputs, axes in (
            (PyOpenColorIO.HUE_HUE, (0.0, 1.0), (-1.0, 2.0), CurveAxes(slope=-1.0, offset=0.5)),
            (PyOpenColorIO.HUE_SAT, (0.0, 1.0), (0.0, 2.0), CurveAxes(scale=0.5)),
            (PyOpenColorIO.HUE_LUM, (0.0, 1.0), (0.0, 2.0), CurveAxes(scale=0.5)),
            (PyOpenColorIO.LUM_SAT, STOPS, (0.0, 2.0), None),
            (PyOpenColorIO.SAT_SAT, (0.0, 2.5), (0.0, 2.5), None),
            (PyOpenColorIO.LUM_LUM, STOPS, STOPS, None),
            (PyOpenColorIO.SAT_LUM, (0.0, 2.5), (0.0, 2.0), None),
        )
    )
    hue_hue, hue_sat, hue_lum, lum_sat, sat_sat, lum_lum, sat_lum = rows
    curves: Annotated[tuple[Knots, ...], Fixed] = msgspec.convert(tuple(tuple(getattr(NEUTRAL_HUE, row.key).getControlPoints()) for row in rows), tuple[Knots, ...], from_attributes=True)

    @property
    @override
    def values(self) -> PyOpenColorIO.GradingHueCurve:
        """Curve splines, hue folding at the neutral grade's own."""
        hue_hue, hue_sat, hue_lum, lum_sat, sat_sat, lum_lum, sat_lum = self.splines
        return PyOpenColorIO.GradingHueCurve(hue_hue, hue_sat, hue_lum, lum_sat, sat_sat, lum_lum, sat_lum, NEUTRAL_HUE.hue_fx)

    @property
    def grade(self) -> PyOpenColorIO.Transform:
        """Native linear hue curve grade."""
        return PyOpenColorIO.GradingHueCurveTransform(values=self.values, style=PyOpenColorIO.GRADING_LIN)

    @staticmethod
    @override
    def alone(curve: PyOpenColorIO.GradingBSplineCurve) -> PyOpenColorIO.Transform:
        """Hue grade drawing the spline alone, held in a slot retyped to the spline's kind."""
        grade = PyOpenColorIO.GradingHueCurve(PyOpenColorIO.GRADING_LIN)
        grade.hue_sat.setSplineType(curve.getSplineType())
        grade.hue_sat = curve
        grade.setDrawCurveOnly(drawcurveonly=True)
        return PyOpenColorIO.GradingHueCurveTransform(values=grade, style=PyOpenColorIO.GRADING_LIN)

    def located(self, _config: PyOpenColorIO.Config, mean: NDArray[numpy.float32], held: Mapping[Identifier, Points]) -> Outcome[dict[Identifier, float]]:
        """Hue inputs at the mean's hue, luma inputs at its luma stops, saturation input at its saturation, and the luma-gain input at the saturation the grade outputs."""
        raw = PyOpenColorIO.Config()

        def at(hue: float, saturation: float, stop: float) -> dict[Identifier, float]:
            inputs = {self.hue_hue.key: hue, self.hue_sat.key: hue, self.hue_lum.key: hue, self.lum_sat.key: stop, self.sat_sat.key: saturation, self.lum_lum.key: stop}
            gains = (max(0.0, read_table(held[row.key], inputs[row.key])) for row in (self.sat_sat, self.lum_sat, self.hue_sat))
            return inputs | {self.sat_lum.key: float(numpy.prod(tuple(gains)))}

        return converted(raw, PyOpenColorIO.FixedFunctionTransform(PyOpenColorIO.FIXED_FUNCTION_RGB_TO_HSY_LIN), mean).bind(
            lambda spaced: converted(raw, lin_to_log(), numpy.full(3, spaced[2], dtype=numpy.float32)).map(lambda stops: at(float(spaced[0]), float(spaced[1]), float(stops[0])))
        )

    @override
    def graded(self, shell: GraphInputs, held: Mapping[Identifier, Points]) -> Outcome[Expr]:
        """Maps HSY through the curve tables in OCIO's saturation then luma order."""

        def table(row: Curve, level: Scalar) -> Expr:
            clip = (row.inputs[0], row.outputs[0], row.inputs[1], row.outputs[1])
            return Expr(kind=bpy.types.ShaderNodeFloatCurve, inputs=(("Factor", 1.0), ("Value", level)), content=Some(CurvePoints(maps=(held[row.key],), clip=clip))).keyed(item_key(row.key, "table"))

        def lifted(spaced: Expr, encoded: Expr) -> Outcome[Expr]:
            hue, saturation, stops = spaced["Red"], spaced["Green"], encoded["Blue"]
            hue_gain, luma_gain, stop_gain, saturation_gain = (
                math("MAXIMUM", table(row, level), 0.0) for row, level in ((self.hue_sat, hue), (self.hue_lum, hue), (self.lum_sat, stops), (self.sat_sat, saturation))
            )
            grown = saturation_gain * stop_gain * hue_gain
            return logarithmic(PyOpenColorIO.TRANSFORM_DIR_INVERSE, table(self.lum_lum, stops)).bind(
                lambda decoded: hsy(
                    shell.config,
                    PyOpenColorIO.TRANSFORM_DIR_INVERSE,
                    rgba(math("FRACT", table(self.hue_hue, hue)), grown, decoded["Blue"] * (1.0 - (1.0 - luma_gain) * math("MINIMUM", grown, 1.0)) * math("MAXIMUM", table(self.sat_lum, grown), 0.0)),
                )
            )

        return hsy(shell.config, PyOpenColorIO.TRANSFORM_DIR_FORWARD, shell.color).bind(lambda spaced: logarithmic(PyOpenColorIO.TRANSFORM_DIR_FORWARD, spaced).bind(partial(lifted, spaced)))


type Grades = Curves | HueCurves

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SPLINES]


def read_table(table: Points, level: float) -> float:
    """Reads a sampled curve table at an input, linear between samples."""
    inputs, outputs = numpy.asarray(table, dtype=numpy.float64).T
    return float(numpy.interp(level, inputs, outputs))


def tables(record: CurveGrade) -> Outcome[dict[Identifier, Points]]:
    """Samples each curve's spline over its input bounds through its transform's processor on an isolated config."""
    raw = PyOpenColorIO.Config()
    return accumulated(curved(raw, record.alone(held), row.inputs).map(lambda channels: (row.key, channels[0])) for row, held in zip(record.rows, record.splines)).map(dict[Identifier, Points])


def rebuilt(record: Grades, curves: tuple[Knots, ...]) -> Outcome[Grades]:
    """Record holding the curves, refused outside their bounds or by OCIO."""
    return catch(lambda: msgspec.structs.replace(record, curves=curves), exception=ValueError)().map_error(partial(Fault.of, Reason.INVALID, type(record)))


# --- [EDITORS]


def _editor_channels(rows: tuple[Curve, ...]) -> tuple[tuple[Curve, ...], ...]:
    """Native editors in grade order, each float curve a single channel."""
    return tuple(tuple(channels) for _, channels in groupby(rows, key=lambda row: row.key if row.node is bpy.types.ShaderNodeFloatCurve else row.node))


def editors(record: CurveGrade) -> tuple[Expr, ...]:
    """Native curve editors holding the knots in their own axes, each keyed by its first row."""
    knots = dict(zip((row.key for row in record.rows), record.curves))

    def editor(rows: tuple[Curve, ...]) -> Expr:
        first = rows[0]
        clip = first.view.default_with(lambda: (min(row.inputs[0] for row in rows), min(row.outputs[0] for row in rows), max(row.inputs[1] for row in rows), max(row.outputs[1] for row in rows)))
        first_map, *rest = (tuple((knot.x, row.axes.shown(knot.x, knot.y)) for knot in knots[row.key]) for row in rows)
        return Expr(kind=first.node, content=Some(CurvePoints(maps=(first_map, *rest), clip=clip, handle="AUTO", clipped=True))).keyed(first.key)

    return tuple(map(editor, _editor_channels(record.rows)))


# --- [COMMANDS]


def revised(addon: Addon, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, change: Callable[[Grades], Outcome[Grades]], /) -> Outcome[bool]:
    """Writes `change` of an entry's record through the curve effect owning it, answering whether the entry changed."""

    def selected(mark: OwnershipTag) -> Option[CompositorEffect[Curves] | CompositorEffect[HueCurves]]:
        return option.of_optional(next((effect for effect in (curves, hue_curves) if any(owner.key == mark.key for owner in effect.ownerships)), None))

    effect = option.of_optional(entry.node_group).bind(partial(OwnershipTag.read, addon.manifest.id)).bind(selected).to_result_with(partial(Fault.of, Reason.ABSENT, entry, member="curve grade"))
    return effect.bind(lambda held: held.revised(addon, scene, entry, change))


def unread(entry: bpy.types.SceneCompositorEffect) -> Faults:
    """Fault of an area that adds nothing to an entry's curves."""
    return Fault.of(Reason.ABSENT, f"Picked area of {entry.name}", member="value its curves lack")


def curve_knot(addon: Addon, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, file: ImageFile) -> Outcome[bool]:
    """Insert curve knots at the stage input's covered mean."""
    config = PyOpenColorIO.GetCurrentConfig()

    def inserted(record: Grades, held: Mapping[Identifier, Points], at: Mapping[Identifier, float]) -> Outcome[Grades]:
        def grown(row: Curve, curve: Knots) -> Knots:
            level = at[row.key]
            position: int = bisect_left(curve, level, key=lambda knot: knot.x)
            return curve if position < len(curve) and curve[position].x == level else (*curve[:position], Knot(x=level, y=read_table(held[row.key], level)), *curve[position:])

        grown_curves = tuple(map(grown, record.rows, record.curves))
        return Error(unread(entry)) if grown_curves == record.curves else rebuilt(record, grown_curves)

    def change(mean: NDArray[numpy.float32], record: Grades) -> Outcome[Grades]:
        return tables(record).bind(lambda held: record.located(config, mean, held).bind(lambda at: inserted(record, held, at)))

    return (
        Samples
        .of(config, file.pixels)
        .bind(lambda samples: samples.mean().to_result_with(partial(unread, entry)))
        .bind(lambda mean: revised(addon, scene, entry, partial(change, mean.astype(numpy.float32))))
    )


def take_curve_edits(call: Call[Named]) -> Outcome[OperatorResult]:
    """Write the curve editors' knots into the entry's curves."""
    addon, name = call.addon, call.properties.name

    def change(entry: bpy.types.SceneCompositorEffect, record: Grades) -> Outcome[Grades]:
        def knots(nodes: OwnedNodes, rows: tuple[Curve, ...]) -> Outcome[tuple[Knots, ...]]:
            return nodes.node(rows[0].key).bind(CurvePoints.read).map(lambda read: tuple(tuple(Knot(x=x, y=row.axes.held(x, y)) for x, y in points) for row, points in zip(rows, read.maps)))

        return (
            grouped(entry)
            .map(lambda tree: OwnedNodes.of(tree, addon.manifest.id))
            .bind(lambda nodes: accumulated(knots(nodes, rows) for rows in _editor_channels(record.rows)))
            .bind(lambda found: rebuilt(record, tuple(chain.from_iterable(found))))
        )

    def taken(scene: bpy.types.Scene) -> Outcome[bool]:
        return (
            option
            .of_optional(scene.compositor_effects.get(name))
            .to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member=name))
            .bind(lambda entry: revised(addon, scene, entry, partial(change, entry)))
        )

    return context_member(call.context, bpy.types.Scene).bind(taken).map(lambda changed: Finished() if changed else Cancelled(reason=f"{name} holds its editors' knots"))


# --- [COMPOSITION] ----------------------------------------------------------------------

COMMANDS: Final = (READ.measuring(curve_knot, icon="EYEDROPPER"), Operator(form=Named, run=take_curve_edits, icon="CHECKMARK"))
curves: Final = CompositorEffect(
    Curves,
    mix=Mix.STRAIGHT,
    pointwise=True,
    synonyms=("curves", "rgb curves", "tone curve", "s-curve", "contrast curve", "master curve", "spline", "color curves"),
    source=lambda _scene: Curves(),
    registers=COMMANDS,
)
hue_curves: Final = CompositorEffect(
    HueCurves,
    mix=Mix.STRAIGHT,
    pointwise=True,
    synonyms=("hue curves", "hue vs hue", "hue vs sat", "hue vs lum", "hsy", "hsl", "selective color", "secondary", "hue correct"),
    source=lambda _scene: HueCurves(),
    registers=COMMANDS,
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Curve", "Knot", "curves", "hue_curves"]
