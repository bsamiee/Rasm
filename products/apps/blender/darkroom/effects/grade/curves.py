"""RGB and HSY grading curves of OCIO's linear curve grades, sampled into compositor curve tables beside native curve editors whose knots the entry takes back, with knots inserted from covered frames."""

from bisect import bisect_left
from collections.abc import Callable, Mapping
from functools import partial
from itertools import chain
from typing import ClassVar, Final, override

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.blender.commands.operators import Answer, Call, Done, Operator, Unchanged
from rasm.blender.data.lifecycle.identity import Identity, Key
from rasm.blender.data.rna.paths import rooted
from rasm.blender.nodes.addressing import owned
from rasm.blender.nodes.content import CurveAxes, CurvePoints, Points
from rasm.blender.nodes.interface import item_key
from rasm.blender.nodes.terms import Expr, math, rgba, Scalar
from rasm.blender.render.compositor.color_ops import hsy, logarithmic
from rasm.blender.render.compositor.effects import CompositorEffect, CompositorRecord, EffectScale, Mix
from rasm.blender.render.compositor.entries import Named
from rasm.blender.render.compositor.inputs import GraphInputs, grouped
from rasm.blender.render.compositor.luts import curved
from rasm.blender.render.compositor.viewers import READ
from rasm.imaging.analysis.metering import Samples
from rasm.imaging.color.processors import converted, lin_to_log, luma
from rasm.imaging.files.images import ImageFile
from rasm.records.faults import accumulated, Fault, joined, Outcome, Reason

from .colorimetry import unread

# --- [TYPES] ----------------------------------------------------------------------------

type Knots = tuple[Knot, ...]
type Grades = Curves | HueCurves

# --- [CONSTANTS] ------------------------------------------------------------------------

NEUTRAL_RGB: Final = PyOpenColorIO.GradingRGBCurve(PyOpenColorIO.GRADING_LIN)
NEUTRAL_HUE: Final = PyOpenColorIO.GradingHueCurve(PyOpenColorIO.GRADING_LIN)
NEUTRAL_KNOTS: Final = tuple(NEUTRAL_RGB.master.getControlPoints())
STOPS: Final = (NEUTRAL_KNOTS[0].x, NEUTRAL_KNOTS[-1].x)

# --- [MODELS] ---------------------------------------------------------------------------


class Knot(msgspec.Struct, frozen=True, kw_only=True, array_like=True):
    """Curve point."""

    x: float
    y: float


class Curve(msgspec.Struct, frozen=True, kw_only=True):
    """Knot curve of a grade under the name of its OCIO curve: its input and output bounds, its most knots, and the native editor holding it in the editor's own axes."""

    key: Key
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
    curves: tuple[Knots, ...]

    def __post_init__(self) -> None:
        """Refuses curves outside their rows' bounds, then a grade OCIO refuses."""
        match (
            catch(self.values.validate, exception=PyOpenColorIO.Exception)()
            if len(self.curves) == len(self.rows) and all(map(Curve.holds, self.rows, self.curves))
            else Error(ValueError(f"{len(self.rows)} curves required, each 2 to {self.rows[0].knots} knots at distinct inputs inside its bounds"))
        ):
            case Error(PyOpenColorIO.Exception() as error):
                raise ValueError(error) from error
            case Error(error):
                raise error
            case Ok():
                return

    @property
    def splines(self) -> tuple[PyOpenColorIO.GradingBSplineCurve, ...]:
        """Spline of each curve in row order."""
        return tuple(map(Curve.spline, self.rows, self.curves))

    @property
    def values(self) -> PyOpenColorIO.GradingRGBCurve | PyOpenColorIO.GradingHueCurve:
        """Native curve values of the grade."""
        raise NotImplementedError


class Curves(CurveGrade, frozen=True, kw_only=True):
    """Maps RGB channels, then all channels, on OCIO's scene-linear stop axis."""

    rows: ClassVar[tuple[Curve, ...]] = tuple(Curve(key=key, inputs=STOPS, outputs=STOPS, knots=15, node=bpy.types.CompositorNodeCurveRGB) for key in ("red", "green", "blue", "master"))
    curves: tuple[Knots, ...] = msgspec.convert(tuple(tuple(getattr(NEUTRAL_RGB, row.key).getControlPoints()) for row in rows), tuple[Knots, ...], from_attributes=True)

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
    def alone(curve: PyOpenColorIO.GradingBSplineCurve) -> PyOpenColorIO.Transform:
        """Master-only RGB curve grade on the stop axis itself."""
        operation = PyOpenColorIO.GradingRGBCurveTransform(values=PyOpenColorIO.GradingRGBCurve(master=curve), style=PyOpenColorIO.GRADING_LIN)
        operation.setBypassLinToLog(True)
        return operation

    def located(self, config: PyOpenColorIO.Config, mean: NDArray[numpy.float32], held: Mapping[Key, Points]) -> Outcome[dict[Key, float]]:
        """Channel inputs at the mean's stops, the master input at the stops of the channel-graded mean's luminance."""
        *channels, master = (row.key for row in self.rows)
        log, raw = lin_to_log(), PyOpenColorIO.Config()

        def solved(entering: NDArray[numpy.float32], weights: NDArray[numpy.float64]) -> Outcome[dict[Key, float]]:
            graded = numpy.asarray([read_table(held[name], float(level)) for name, level in zip(channels, entering)], dtype=numpy.float32)
            return (
                converted(raw, PyOpenColorIO.GroupTransform([log], direction=PyOpenColorIO.TRANSFORM_DIR_INVERSE), graded)
                .bind(lambda linear: converted(raw, log, numpy.full(3, float(linear @ weights), dtype=numpy.float32)))
                .map(lambda stops: dict(zip(channels, map(float, entering))) | {master: float(stops[0])})
            )

        return joined(solved, converted(raw, log, mean), luma(config))

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Applies channel tables, then the master table, on the stop axis, beside the curve editors."""
        low, high = STOPS
        flat: Points = ((low, low), (high, high))

        def table(key: Key, image: Expr, maps: tuple[Points, Points, Points, Points]) -> Expr:
            return Expr(
                kind=bpy.types.CompositorNodeCurveRGB,
                inputs=(("Image", image), ("Fac", 1.0), ("Black Level", (0.0, 0.0, 0.0, 1.0)), ("White Level", (1.0, 1.0, 1.0, 1.0))),
                members={("mapping", "tone"): "STANDARD"},
                content=Some(CurvePoints(maps=maps, clip=Some((low, low, high, high)))),
                socket="Image",
                socket_type=bpy.types.NodeSocketColor,
            ).keyed(key)

        def built(held: Mapping[Key, Points]) -> Outcome[Expr]:
            red, green, blue, master = (held[row.key] for row in Curves.rows)
            return logarithmic(PyOpenColorIO.TRANSFORM_DIR_FORWARD, shell.color).bind(
                lambda logged: logarithmic(PyOpenColorIO.TRANSFORM_DIR_INVERSE, table("master_table", table("channel_table", logged, (red, green, blue, flat)), (flat, flat, flat, master)))
            )

        return tables(self).bind(built).map(lambda result: result.keeping(*editors(self)))


class HueCurves(CurveGrade, frozen=True, kw_only=True):
    """Maps hue, saturation, and luma through OCIO's scene-linear HSY grade."""

    hue_hue: ClassVar[Curve] = Curve(
        key="hue_hue",
        inputs=(0.0, 1.0),
        outputs=(-1.0, 2.0),
        knots=8,
        node=bpy.types.CompositorNodeHueCorrect,
        axes=CurveAxes(slope=-1.0, offset=0.5),
        view=Some((0.0, 0.0, 1.0, 1.0)),
        hue=PyOpenColorIO.HUE_HUE,
    )
    hue_sat: ClassVar[Curve] = Curve(key="hue_sat", inputs=(0.0, 1.0), outputs=(0.0, 2.0), knots=8, node=bpy.types.CompositorNodeHueCorrect, axes=CurveAxes(scale=0.5), hue=PyOpenColorIO.HUE_SAT)
    hue_lum: ClassVar[Curve] = Curve(key="hue_lum", inputs=(0.0, 1.0), outputs=(0.0, 2.0), knots=8, node=bpy.types.CompositorNodeHueCorrect, axes=CurveAxes(scale=0.5), hue=PyOpenColorIO.HUE_LUM)
    lum_sat: ClassVar[Curve] = Curve(key="lum_sat", inputs=STOPS, outputs=(0.0, 2.0), knots=8, hue=PyOpenColorIO.LUM_SAT)
    sat_sat: ClassVar[Curve] = Curve(key="sat_sat", inputs=(0.0, 2.5), outputs=(0.0, 2.5), knots=8, hue=PyOpenColorIO.SAT_SAT)
    lum_lum: ClassVar[Curve] = Curve(key="lum_lum", inputs=STOPS, outputs=STOPS, knots=8, hue=PyOpenColorIO.LUM_LUM)
    sat_lum: ClassVar[Curve] = Curve(key="sat_lum", inputs=(0.0, 2.5), outputs=(0.0, 2.0), knots=8, hue=PyOpenColorIO.SAT_LUM)
    rows: ClassVar[tuple[Curve, ...]] = (hue_hue, hue_sat, hue_lum, lum_sat, sat_sat, lum_lum, sat_lum)
    curves: tuple[Knots, ...] = msgspec.convert(tuple(tuple(getattr(NEUTRAL_HUE, row.key).getControlPoints()) for row in rows), tuple[Knots, ...], from_attributes=True)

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
    def alone(curve: PyOpenColorIO.GradingBSplineCurve) -> PyOpenColorIO.Transform:
        """Hue grade drawing the spline alone, held in a slot retyped to the spline's kind."""
        grade = PyOpenColorIO.GradingHueCurve(PyOpenColorIO.GRADING_LIN)
        grade.hue_sat.setSplineType(curve.getSplineType())
        grade.hue_sat = curve
        grade.setDrawCurveOnly(drawcurveonly=True)
        transform: PyOpenColorIO.Transform = PyOpenColorIO.GradingHueCurveTransform(values=grade, style=PyOpenColorIO.GRADING_LIN)
        return transform

    def located(self, _config: PyOpenColorIO.Config, mean: NDArray[numpy.float32], held: Mapping[Key, Points]) -> Outcome[dict[Key, float]]:
        """Hue inputs at the mean's hue, luma inputs at its luma stops, saturation input at its saturation, and the luma-gain input at the saturation the grade outputs."""
        raw = PyOpenColorIO.Config()

        def at(hue: float, saturation: float, stop: float) -> dict[Key, float]:
            inputs = {self.hue_hue.key: hue, self.hue_sat.key: hue, self.hue_lum.key: hue, self.lum_sat.key: stop, self.sat_sat.key: saturation, self.lum_lum.key: stop}
            gains = (max(0.0, read_table(held[row.key], inputs[row.key])) for row in (self.sat_sat, self.lum_sat, self.hue_sat))
            return inputs | {self.sat_lum.key: float(numpy.prod(tuple(gains)))}

        return converted(raw, PyOpenColorIO.FixedFunctionTransform(PyOpenColorIO.FIXED_FUNCTION_RGB_TO_HSY_LIN), mean).bind(
            lambda spaced: converted(raw, lin_to_log(), numpy.full(3, spaced[2], dtype=numpy.float32)).map(lambda stops: at(float(spaced[0]), float(spaced[1]), float(stops[0])))
        )

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Maps HSY through the curve tables in OCIO's saturation then luma order, beside the curve editors."""

        def built(held: Mapping[Key, Points]) -> Outcome[Expr]:
            def table(row: Curve, level: Scalar) -> Expr:
                clip = (row.inputs[0], row.outputs[0], row.inputs[1], row.outputs[1])
                return Expr(kind=bpy.types.ShaderNodeFloatCurve, inputs=(("Factor", 1.0), ("Value", level)), content=Some(CurvePoints(maps=(held[row.key],), clip=Some(clip)))).keyed(
                    item_key(row.key, "table")
                )

            def lifted(hue: Expr, saturation: Expr, stops: Expr) -> Outcome[Expr]:
                hue_gain, luma_gain, stop_gain, saturation_gain = (
                    math("MAXIMUM", table(row, level), 0.0) for row, level in ((HueCurves.hue_sat, hue), (HueCurves.hue_lum, hue), (HueCurves.lum_sat, stops), (HueCurves.sat_sat, saturation))
                )
                grown = saturation_gain * stop_gain * hue_gain
                return logarithmic(PyOpenColorIO.TRANSFORM_DIR_INVERSE, table(HueCurves.lum_lum, stops)).bind(
                    lambda decoded: hsy(
                        shell.config,
                        PyOpenColorIO.TRANSFORM_DIR_INVERSE,
                        rgba(
                            math("FRACT", table(HueCurves.hue_hue, hue)),
                            grown,
                            decoded["Blue"] * (1.0 - (1.0 - luma_gain) * math("MINIMUM", grown, 1.0)) * math("MAXIMUM", table(HueCurves.sat_lum, grown), 0.0),
                        ),
                    )
                )

            return hsy(shell.config, PyOpenColorIO.TRANSFORM_DIR_FORWARD, shell.color).bind(
                lambda spaced: logarithmic(PyOpenColorIO.TRANSFORM_DIR_FORWARD, spaced).bind(lambda encoded: lifted(spaced["Red"], spaced["Green"], encoded["Blue"]))
            )

        return tables(self).bind(built).map(lambda result: result.keeping(*editors(self)))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SPLINES]


def read_table(table: Points, level: float) -> float:
    """Reads a sampled curve table at an input, linear between samples."""
    inputs, outputs = numpy.asarray(table, dtype=numpy.float64).T
    return float(numpy.interp(level, inputs, outputs))


def tables(record: Grades) -> Outcome[dict[Key, Points]]:
    """Samples each curve's spline over its input bounds through its transform's processor on an isolated config."""
    raw = PyOpenColorIO.Config()
    return accumulated(curved(raw, record.alone(held), row.inputs).map(lambda channels: (row.key, channels[0])) for row, held in zip(record.rows, record.splines)).map(dict[Key, Points])


def rebuilt(record: Grades, curves: tuple[Knots, ...]) -> Outcome[Grades]:
    """Record holding the curves, refused outside their bounds or by OCIO."""
    return catch(lambda: msgspec.structs.replace(record, curves=curves), exception=ValueError)().map_error(partial(Fault.of, Reason.INVALID, type(record)))


# --- [EDITORS]


def shared(rows: tuple[Curve, ...]) -> tuple[tuple[int, ...], ...]:
    """Row positions of each native editor, rows of one editor class past the float curve sharing its node under the first row's key."""
    kinds = tuple(dict.fromkeys(row.node for row in rows if row.node is not bpy.types.ShaderNodeFloatCurve))
    return (*(tuple(index for index, row in enumerate(rows) if row.node is kind) for kind in kinds), *((index,) for index, row in enumerate(rows) if row.node is bpy.types.ShaderNodeFloatCurve))


def editors(record: Grades) -> tuple[Expr, ...]:
    """Native curve editors holding the knots in their own axes, each keyed by its first row."""

    def editor(positions: tuple[int, ...]) -> Expr:
        rows = tuple(record.rows[index] for index in positions)
        first = rows[0]
        clip = first.view.default_with(lambda: (min(row.inputs[0] for row in rows), min(row.outputs[0] for row in rows), max(row.inputs[1] for row in rows), max(row.outputs[1] for row in rows)))
        first_map, *rest = (tuple((knot.x, row.axes.shown(knot.x, knot.y)) for knot in record.curves[index]) for row, index in zip(rows, positions))
        return Expr(kind=first.node, content=Some(CurvePoints(maps=(first_map, *rest), clip=Some(clip), handle="AUTO", clipped=True))).keyed(first.key)

    return tuple(map(editor, shared(record.rows)))


# --- [COMMANDS]


def revised(identity: Identity, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, change: Callable[[Grades], Outcome[Grades]], /) -> Outcome[bool]:
    """Writes `change` of an entry's record through the curve effect owning it, answering whether the entry changed."""
    effect = curves if entry in curves.entries(identity, scene) else hue_curves
    return effect.revised(identity, scene, entry, change)


def curve_knot(identity: Identity, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, file: ImageFile) -> Outcome[bool]:
    """Insert curve knots at the stage input's covered mean."""
    config = PyOpenColorIO.GetCurrentConfig()

    def inserted(record: Grades, held: Mapping[Key, Points], at: Mapping[Key, float]) -> Outcome[Grades]:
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
        .bind(lambda mean: revised(identity, scene, entry, partial(change, mean.astype(numpy.float32))))
    )


def take_curve_edits(call: Call[Named]) -> Outcome[Answer]:
    """Write the curve editors' knots into the entry's curves."""
    identity, name = call.identity, call.properties.name

    def change(entry: bpy.types.SceneCompositorEffect, record: Grades) -> Outcome[Grades]:
        def knots(nodes: Mapping[Key, bpy.types.Node], positions: tuple[int, ...]) -> Outcome[tuple[tuple[int, Knots], ...]]:
            first = record.rows[positions[0]]
            return (
                option
                .of_optional(nodes.get(first.key))
                .to_result_with(partial(Fault.of, Reason.ABSENT, entry.name, member=first.key))
                .bind(CurvePoints.read)
                .map(lambda read: tuple((index, tuple(Knot(x=x, y=record.rows[index].axes.held(x, y)) for x, y in points)) for index, points in zip(positions, read.maps)))
            )

        return (
            grouped(entry)
            .map(lambda tree: owned(tree, identity))
            .bind(lambda nodes: accumulated(knots(nodes, positions) for positions in shared(record.rows)))
            .bind(lambda found: rebuilt(record, tuple(dict(chain.from_iterable(found))[index] for index in range(len(record.rows)))))
        )

    def taken(scene: bpy.types.Scene) -> Outcome[bool]:
        return curves.named(identity, scene, name).or_else_with(lambda _: hue_curves.named(identity, scene, name)).bind(lambda entry: revised(identity, scene, entry, partial(change, entry)))

    return rooted(bpy.types.Scene, call.context).bind(taken).map(lambda changed: Done() if changed else Unchanged(reason=f"{name} holds its editors' knots"))


# --- [COMPOSITION] ----------------------------------------------------------------------

COMMANDS: Final = (READ.measuring(curve_knot, icon=Some("EYEDROPPER")), Operator(form=Named, run=take_curve_edits, icon=Some("CHECKMARK")))
curves: Final = CompositorEffect(
    Curves,
    mix=Mix.STRAIGHT,
    pointwise=True,
    scale=EffectScale.BROAD,
    synonyms=("curves", "rgb curves", "tone curve", "s-curve", "contrast curve", "master curve", "spline", "color curves"),
    registers=COMMANDS,
)
hue_curves: Final = CompositorEffect(
    HueCurves,
    mix=Mix.STRAIGHT,
    pointwise=True,
    scale=EffectScale.BROAD,
    synonyms=("hue curves", "hue vs hue", "hue vs sat", "hue vs lum", "hsy", "hsl", "selective color", "secondary", "hue correct"),
    registers=COMMANDS,
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Curve", "Curves", "HueCurves", "Knot", "curves", "hue_curves"]
