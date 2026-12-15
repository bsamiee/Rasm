using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Input.Gumballs;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rhino;
using Rhino.DocObjects;
using Rhino.UI.Gumball;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Handle(WidgetPart Grip) {
    public Option<Bound> Steps { get; init; }
    public Drag Drag { get; init; } = new();
    public Seq<Graduation> Graduations { get; init; }

    public static implicit operator Widget(Handle handle) => handle.Shown;

    public static Widget operator +(Handle left, Widget right) => left.Shown + right;

    // --- [RING]

    private WidgetPart Gripped
        => Grip with {
            Step = Steps | Grip.Step,
            Input = Grip.Input switch {
                PartInput.Hold { Drag: var own } => new PartInput.Hold(own with {
                    Guide = Drag.Guide == new Guide() ? own.Guide : Drag.Guide,
                    Limits = own.Limits + Drag.Limits,
                    Joins = own.Joins + Drag.Joins,
                    Snaps = own.Snaps + Drag.Snaps,
                    SnapPoints = own.SnapPoints + Drag.SnapPoints,
                    SnapCurves = own.SnapCurves + Drag.SnapCurves,
                    ConstructionPoints = own.ConstructionPoints + Drag.ConstructionPoints,
                    Previews = own.Previews + Drag.Previews,
                    Pressure = own.Pressure | Drag.Pressure,
                    Distance = own.Distance | Drag.Distance,
                    Base = own.Base | Drag.Base,
                }),
                PartInput.Passive or PartInput.Press or PartInput.Choose or PartInput.Enclose or PartInput.Carry => Grip.Input,
            },
        };

    private Widget Shown
        => Gripped switch {
            { Input: PartInput.Hold { Drag: var drag } } grip => new Widget([grip, .. drag.Motions.Map((motion, index) => Travel(grip, motion, drag, index)).Flatten(), .. Ruled(grip, drag)]),
            var grip => grip,
        };

    private Seq<WidgetPart> Ruled(WidgetPart grip, Drag drag)
        => Graduations.IsEmpty
            ? []
            : drag.Motions.Last.Bind(static motion => motion is Motion.Along { Rail: var rail } ? Some(rail) : None).Map(rail => Seq(
                new WidgetPart(new Primitive.Ruler(rail, Graduations) { Labeled = false }) { Role = WidgetRole.Tick, Group = Some(grip), Shown = Some(1d - Handles.Engaged(grip)), Style = Handles.Resting },
                new WidgetPart(new Primitive.Ruler(rail, Graduations)) { Role = WidgetRole.Tick, Group = Some(grip), Shown = Some(Handles.Engaged(grip)) })).IfNone([]);

    private static Seq<WidgetPart> Travel(WidgetPart grip, Motion motion, Drag drag, int index)
        => (BoundComponents.Of(motion.By).Bind(codec => codec.Rows(motion.By)).ToOption(), Handles.Lined(motion)) switch {
            ( { IsSome: true } rows, true) => rows.Bind(held => held.Head).Map(row => Traveled(
                grip,
                motion,
                row,
                Handles.Traced(grip, motion, row.Range, row.Format),
                Handles.Engaged(grip),
                grip.Motions.Filter(held => !drag.Motions.Exists(moved => ReferenceEquals(moved, held))).Strict() + drag.Motions.Take(index),
                drag.Limits.At(drag.Motions.Take(index).Sum(static held => BoundComponents.Of(held.By).Map(static codec => codec.Count).IfFail(0)))
                    | (double.IsFinite(row.Range.T0) && double.IsFinite(row.Range.T1) && row.Range.T0 > double.MinValue && row.Range.T1 < double.MaxValue
                        ? Some<(Scalar Low, Scalar High)>((row.Range.T0, row.Range.T1))
                        : None))).IfNone([]),
            _ => [],
        };

    private static Seq<WidgetPart> Traveled(
        WidgetPart grip, Motion motion, (Interval Range, Interval Soft, double Increment, double Origin, Option<double> Rest, ReadoutFormat Format, rasm_rhino_component_flags Flags) row,
        (Func<Scalar, Scalar, Primitive> Span, Func<Scalar, Primitive> Stop) traced, Scalar engaged, Seq<Motion> outer, Option<(Scalar Low, Scalar High)> limit)
        => limit.Map(bounds => Guide(grip, outer, engaged, traced.Span(bounds.Low, bounds.High), traced.Stop(bounds.Low), traced.Stop(bounds.High))).ToSeq()
            + row.Rest.Map(rest => Seq(
                Guide(grip, outer, engaged, traced.Stop(rest)) with { Role = WidgetRole.Tick },
                Guide(grip, grip.Motions, 1d - motion.By.Number().Is(rest), new Primitive.Path(ScalarPoint.Origin)) with { Role = WidgetRole.Modified, Frame = grip.Frame })).IfNone([])
            + (row.Soft != row.Range ? Seq(
                Guide(grip, outer, motion.By.Number() < row.Soft.Min, traced.Span(row.Soft.Min, motion.By.Number())),
                Guide(grip, outer, motion.By.Number() > row.Soft.Max, traced.Span(motion.By.Number(), row.Soft.Max))) : []);

    private static WidgetPart Guide(WidgetPart grip, Seq<Motion> motions, Scalar shown, params Seq<Primitive> primitives)
        => new(primitives) { Role = WidgetRole.Guide, Group = Some(grip), Motions = motions, Shown = Some(shown) };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Handles {
    private static readonly Primitive s_origin = new Primitive.Path(ScalarPoint.Origin);

    internal static WidgetStyle Resting { get; } = new() { Opacity = Some<Scalar>(0.3d) };

    // --- [HANDLES]

    public static Handle Of(Drag drag)
        => new(new WidgetPart(s_origin) {
            Role = WidgetRole.Handle,
            Frame = new PartFrame.Model(drag.Motions.Head.Map(static motion => motion.Frame).IfNone(Plane.WorldXY)),
            Motions = drag.Motions,
            Input = new PartInput.Hold(drag),
            Readout = drag.Motions.Last.Map(static motion => (Readout)motion.By),
        });

    public static Handle Point(Bound<Point3d> at, Option<Plane> on = default)
        => Of(new Drag(new Motion.Translate(at, Plane.WorldXY, Axes.XYZ)) {
            Guide = new Guide { Constraint = on.Map(static plane => (GuideConstraint)new GuideConstraint.OnPlane(plane)) },
        });

    public static Handle Along(Bound<double> value, Ray3d path) => Of(new Motion.Translate(value, new Plane(path.Position, path.Direction), Axes.Z));

    public static Handle Along(Bound<double> value, Curve path)
        => Of(new Motion.Along(value, Ranged(value).Map(range => new Rail(path, range.T0, range.T1)).IfNone(() => new Rail(path, 0d, path.GetLength()))));

    public static Handle Around(Bound<double> angle, Circle path)
        => Of(new Motion.Along(angle, new Rail(new ArcCurve(path), 0d, double.Tau))) with { Graduations = Graduation.Angular(DimensionStyle.AngleDisplayFormat.DecimalDegrees) };

    public static Handle Frame(Bound<Plane> frame, GumballDirections directions)
        => new(new WidgetPart(s_origin) {
            Role = WidgetRole.Handle,
            Frame = new PartFrame.Model(frame.Value.IfNone(Plane.WorldXY)),
            Readout = Some(new Readout(new ReadoutRun.Displacement())),
            Input = new PartInput.Press(new StateEdit((on, _) =>
                from doc in IO.lift(() => (on.Bind(static held => Optional(held.Document)) || Optional(RhinoDoc.ActiveDoc)).ToFin(Fault.Of(RhinoReason.Missing, typeof(RhinoDoc))))
                from plane in IO.lift(frame.Value.ToFin(Fault.Of(RhinoReason.Missing, frame.Key)))
                from moved in Prompt.Of(frame.Name, new GumballRequest(new GumballFrame { Plane = plane }, []) { Directions = Some(directions) }).Ask(doc)
                from written in frame.Write(EditPhase.Commit, new Plane(moved.Moved * plane.Origin, moved.Moved * plane.XAxis, moved.Moved * plane.YAxis))
                select written)),
        });

    // --- [RINGS]

    internal static Scalar Engaged(WidgetPart grip) => grip.In(WidgetStyleState.Hover).Max(grip.In(WidgetStyleState.Pressed));

internal static bool Lined(Motion motion)
    => motion switch {
        Motion.Translate { Axes: var axes } => uint.IsPow2(axes.Mask),
        Motion.Rotate { Axes: var axes } => uint.IsPow2(axes.Mask),
        Motion.Scale or Motion.Along => true,
    };

internal static (Func<Scalar, Scalar, Primitive> Span, Func<Scalar, Primitive> Stop) Traced(WidgetPart grip, Motion motion, Interval range, ReadoutFormat format)
    => motion switch {
        Motion.Translate { Plane: var plane, Axes: var axes } => Placed(at => ScalarPoint.On(Across(plane, axes), 0d, 0d, Mapped(motion, range, at))),
        Motion.Rotate { Plane: var plane, Axes: var axes } => Swept(grip, motion, range, Across(plane, axes), motion.Origin.IfNone(plane.Origin)),
        Motion.Scale { Plane: var plane } => Placed(at => ((ScalarPoint)plane.Origin).Toward(ScalarPoint.Of(grip), Mapped(motion, range, at) / Mapped(motion, range, motion.By.Number()))),
        Motion.Along { Rail: var rail } => (
            (from, to) => new Primitive.Ruler(rail, []) { Drawn = Some((from, to)), Labeled = false },
            at => new Primitive.Ruler(rail, [new Graduation(1d, 1, format) { Marks = [at] }]) { Drawn = Some((at, at)), Labeled = false }),
    };

private static (Func<Scalar, Scalar, Primitive> Span, Func<Scalar, Primitive> Stop) Swept(WidgetPart grip, Motion motion, Interval range, Plane plane, ScalarPoint center)
    => (
        (from, to) => new Primitive.Sector(plane, ScalarPoint.Of(grip).Distance(center), Mapped(motion, range, from), Mapped(motion, range, to)) { Origin = Some(center) },
        at => new Primitive.Path(center.Around(plane, ScalarPoint.Of(grip).Distance(center), Mapped(motion, range, at))));

private static (Func<Scalar, Scalar, Primitive> Span, Func<Scalar, Primitive> Stop) Placed(Func<Scalar, ScalarPoint> place)
    => ((from, to) => new Primitive.Path(place(from), place(to)), at => new Primitive.Path(place(at)));

private static Scalar Mapped(Motion motion, Interval range, Scalar value)
    => motion.Spans.Head.Map(span => span.From + (span.To - span.From) * (range.Length switch {
        0d => (Scalar)0d,
        var length => (value - range.T0) / length,
    })).IfNone(value);

internal static Plane Across(Plane plane, Axes axes)
    => axes == Axes.X ? new Plane(plane.Origin, plane.YAxis, plane.ZAxis) : axes == Axes.Y ? new Plane(plane.Origin, plane.ZAxis, plane.XAxis) : plane;

internal static Option<Interval> Ranged(Bound bound)
    => BoundComponents.Of(bound).Bind(codec => codec.Rows(bound)).ToOption().Bind(static rows => rows.Head)
        .Map(static row => row.Range)
        .Filter(static range => range.T0 > double.MinValue && range.T1 < double.MaxValue && double.IsFinite(range.Length));
}
