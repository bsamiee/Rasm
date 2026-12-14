using Rasm.RhinoCommon.UI.Numeric;
using Rhino.Display;

namespace Rasm.RhinoCommon.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Handles {

    // --- [SHAPES]

    public static WidgetStyle Dot { get; } = new() { Point = PointStyle.RoundControlPoint };

    public static WidgetStyle Square { get; } = new() { Point = PointStyle.ControlPoint };

    public static WidgetStyle Diamond { get; } = new() { Point = PointStyle.DiamondControlPoint };

    private static readonly Primitive s_origin = new Primitive.Path(Place.Origin);

    // --- [GRIPS]

    public static Part Grip(Drag drag)
        => new(s_origin) {
            Role = WidgetRole.Handle,
            Style = drag.Motions.Last.Exists(static motion => motion.By.Measure.Components.Head.Exists(static component => component.Discrete)) ? Diamond : WidgetStyle.Empty,
            Frame = new PartFrame.Model(drag.Motions.Head.Map(PlaneOf).IfNone(Plane.WorldXY)),
            Motions = drag.Motions,
            Input = new PartInput.Hold(drag),
            Readout = drag.Motions.Last.Map(static motion => (Readout)motion.By),
        };

    public static Widget Ring(Drag drag) => Ring(Grip(drag));

    public static Widget Ring(Part grip)
        => grip.Input.SwitchPartially(grip, @default: static (part, _) => (Widget)part, hold: static (part, held) => Ring(part, held.Drag));

    private static Widget Ring(Part grip, Drag drag) {
        Scalar engaged = Engaged(grip);
        Seq<Motion> outside = grip.Motions.Filter(held => !drag.Motions.Exists(motion => ReferenceEquals(motion, held))).Strict();
        Seq<int> offsets = drag.Motions.Scan(0, static (at, motion) => at + motion.By.Measure.Components.Count).Strict();
        return new([grip, .. drag.Motions.Map((motion, index) => Travel(grip, motion, engaged, outside + drag.Motions.Take(index), drag.Limits.At(offsets[index]))).Flatten()]);
    }

    public static Widget Slide(Property<double> by, Plane along) => Ring(new Motion.Translate(by, along, Axes.X));

    public static Widget Free(Property<Point3d> at) => Ring(new Motion.Translate(at, Plane.WorldXY, Axes.XYZ));

    internal static Scalar Engaged(Part grip) => grip.In(WidgetStyleState.Hover).Max(grip.In(WidgetStyleState.Pressed));

    // --- [TRAVEL]

    private static Seq<Part> Travel(Part grip, Motion motion, Scalar engaged, Seq<Motion> outer, Option<(Scalar Low, Scalar High)> limit)
        => motion.By.Measure.Components is [var component] && Lined(motion)
            ? Travel(grip, motion, component, engaged, outer, limit | Bounded(component.Range), Traced(grip, motion, component))
            : [];

    private static Seq<Part> Travel(
        Part grip, Motion motion, MeasureComponent component, Scalar engaged, Seq<Motion> outer, Option<(Scalar Low, Scalar High)> limit, (Func<Scalar, Scalar, Primitive> Span, Func<Scalar, Primitive> Stop) traced)
        => limit.Map(bounds => Guide(grip, outer, engaged, traced.Span(bounds.Low, bounds.High), traced.Stop(bounds.Low), traced.Stop(bounds.High))).ToSeq()
        + component.Range.Rest.Map(rest => Seq(
            Guide(grip, outer, engaged, traced.Stop(rest)) with { Role = WidgetRole.Tick },
            Guide(grip, grip.Motions, 1d - motion.By[0].Is(rest), s_origin) with { Role = WidgetRole.Modified, Frame = grip.Frame })).IfNone([])
        + component.Soft.Map(soft => Seq(
            Guide(grip, outer, motion.By[0] < soft.Min, traced.Span(soft.Min, motion.By[0])),
            Guide(grip, outer, motion.By[0] > soft.Max, traced.Span(motion.By[0], soft.Max)))).IfNone([]);

    private static Part Guide(Part grip, Seq<Motion> motions, Scalar shown, params Seq<Primitive> primitives)
        => new(primitives) { Role = WidgetRole.Guide, Group = Some(grip), Motions = motions, Shown = Some(shown) };

    private static (Func<Scalar, Scalar, Primitive> Span, Func<Scalar, Primitive> Stop) Traced(Part grip, Motion motion, MeasureComponent component)
        => motion.Switch(
            (Grip: grip, Component: component),
            translate: static (state, held) => Placed(at => Place.On(Across(held.Plane, held.Axes), 0d, 0d, Mapped(held, state.Component, at))),
            rotate: static (state, held) => {
                (Plane plane, Place center) = (Across(held.Plane, held.Axes), held.Origin.IfNone((Place)held.Plane.Origin));
                Scalar radius = Place.Of(state.Grip).Distance(center);
                return (
                    (from, to) => new Primitive.Sector(plane, radius, Mapped(held, state.Component, from), Mapped(held, state.Component, to)) { Origin = Some(center) },
                    at => new Primitive.Path(center.Around(plane, radius, Mapped(held, state.Component, at))));
            },
            scale: static (state, held) => Placed(at =>
                ((Place)held.Plane.Origin).Toward(Place.Of(state.Grip), Mapped(held, state.Component, at) / Mapped(held, state.Component, held.By[0]))),
            along: static (state, held) => (
                (from, to) => new Primitive.Ruler(held.Rail, []) { Drawn = Some((from, to)), Labeled = false },
                at => new Primitive.Ruler(held.Rail, [new Graduation(1d, 1, state.Component.Format) { Marks = [at] }]) { Drawn = Some((at, at)), Labeled = false }));

    private static (Func<Scalar, Scalar, Primitive> Span, Func<Scalar, Primitive> Stop) Placed(Func<Scalar, Place> place)
        => ((from, to) => new Primitive.Path(place(from), place(to)), at => new Primitive.Path(place(at)));

    // --- [MAPS]

    private static Option<(Scalar Low, Scalar High)> Bounded(NumberRange range)
        => range.Low > double.MinValue && range.High < double.MaxValue ? Some<(Scalar Low, Scalar High)>((range.Low, range.High)) : None;

    private static Scalar Mapped(Motion motion, MeasureComponent component, Scalar value)
        => motion.Spans.Head.Map(span => span.From + (span.To - span.From) * component.Fraction(value, new Interval(component.Range.Low, component.Range.High))).IfNone(value);

    internal static Plane Across(Plane plane, Axes axes)
        => axes == Axes.X ? new Plane(plane.Origin, plane.YAxis, plane.ZAxis) : axes == Axes.Y ? new Plane(plane.Origin, plane.ZAxis, plane.XAxis) : plane;

    private static bool Lined(Motion motion)
        => motion.Switch(translate: static held => uint.IsPow2(held.Axes.Mask), rotate: static held => uint.IsPow2(held.Axes.Mask), scale: static _ => true, along: static _ => true);

    private static Plane PlaneOf(Motion motion)
        => motion.Switch(translate: static held => held.Plane, rotate: static held => held.Plane, scale: static held => held.Plane, along: static _ => Plane.WorldXY);
}
