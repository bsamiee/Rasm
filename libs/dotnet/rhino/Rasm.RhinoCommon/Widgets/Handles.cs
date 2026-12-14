using Rasm.RhinoCommon.UI.Numeric;
using Rhino.Display;

namespace Rasm.RhinoCommon.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Handles {

    // --- [SHAPES]

    public static WidgetStyle Dot { get; } = new() { Point = PointStyle.RoundControlPoint };

    public static WidgetStyle Square { get; } = new() { Point = PointStyle.ControlPoint };

    public static WidgetStyle Diamond { get; } = new() { Point = PointStyle.DiamondControlPoint };

    private static readonly Primitive s_origin = new Primitive.Path(new Place(0d, 0d, 0d));

    // --- [GRIPS]

    public static Part Grip(Drag drag)
        => new(s_origin) {
            Role = WidgetRole.Handle,
            Style = drag.Motions.Last.Exists(static motion => Discrete(motion.By)) ? Diamond : WidgetStyle.Empty,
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
        Seq<Motion> outside = grip.Motions.Filter(held => !drag.Motions.Exists(motion => motion == held)).Strict();
        Seq<int> offsets = drag.Motions.Scan(0, static (at, motion) => at + motion.By.Measure.Components.Count).Strict();
        return new([grip, .. drag.Motions.Map((motion, index) => Travel(grip, motion, engaged, outside + drag.Motions.Take(index), drag.Limits.At(offsets[index]))).Flatten()]);
    }

    public static Widget Slide(Property<double> by, Plane along) => Ring(new Motion.Translate(by, along, Axes.X));

    public static Widget Free(Property<Point3d> at) => Ring(new Motion.Translate(at, Plane.WorldXY, Axes.XYZ));

    internal static Scalar Engaged(Part grip) => grip.In(WidgetStyleState.Hover).Max(grip.In(WidgetStyleState.Pressed));

    // --- [TRAVEL]

    private static Seq<Part> Travel(Part grip, Motion motion, Scalar engaged, Seq<Motion> outer, Option<(Scalar Low, Scalar High)> limit)
        => motion.By.Measure.Components is [var component] && Lined(motion)
            ? Seq(
                (limit | Bounded(component.Range)).Map(bounds => Guide(grip, outer, engaged, Span(grip, motion, component, bounds), Stop(grip, motion, component, bounds.Low), Stop(grip, motion, component, bounds.High))),
                component.Range.Rest.Map(rest => Guide(grip, outer, engaged, Stop(grip, motion, component, rest)) with { Role = WidgetRole.Tick }),
                component.Range.Rest.Map(rest => Guide(grip, grip.Motions, 1d - motion.By[0].Is(rest), s_origin) with { Role = WidgetRole.Modified, Frame = grip.Frame }),
                component.Soft.Map(soft => Guide(grip, outer, motion.By[0] < soft.Min, Span(grip, motion, component, (soft.Min, motion.By[0])))),
                component.Soft.Map(soft => Guide(grip, outer, motion.By[0] > soft.Max, Span(grip, motion, component, (motion.By[0], soft.Max))))).Somes()
            : [];

    private static Part Guide(Part grip, Seq<Motion> motions, Scalar shown, params Seq<Primitive> primitives)
        => new(primitives) { Role = WidgetRole.Guide, Group = Some(grip), Motions = motions, Shown = Some(shown) };

    private static Primitive Span(Part grip, Motion motion, MeasureComponent component, (Scalar Low, Scalar High) bounds)
        => motion.Switch(
            (Grip: grip, Component: component, Bounds: bounds),
            translate: static (state, held) =>
                (Primitive)new Primitive.Path(Displaced(held.Plane, held.Axes, Mapped(held, state.Component, state.Bounds.Low)), Displaced(held.Plane, held.Axes, Mapped(held, state.Component, state.Bounds.High))),
            rotate: static (state, held) => new Primitive.Sector(Turned(held.Plane, held.Axes), Radius(state.Grip, held), Mapped(held, state.Component, state.Bounds.Low), Mapped(held, state.Component, state.Bounds.High)) {
                Origin = Some(Center(held)),
            },
            scale: static (state, held) => new Primitive.Path(Scaled(state.Grip, held, state.Component, state.Bounds.Low), Scaled(state.Grip, held, state.Component, state.Bounds.High)),
            along: static (state, held) => new Primitive.Ruler(held.Rail, []) { Drawn = Some(state.Bounds), Labeled = false });

    private static Primitive Stop(Part grip, Motion motion, MeasureComponent component, Scalar value)
        => motion.Switch(
            (Grip: grip, Component: component, Value: value),
            translate: static (state, held) => (Primitive)new Primitive.Path(Displaced(held.Plane, held.Axes, Mapped(held, state.Component, state.Value))),
            rotate: static (state, held) => new Primitive.Path(Center(held).Around(Turned(held.Plane, held.Axes), Radius(state.Grip, held), Mapped(held, state.Component, state.Value))),
            scale: static (state, held) => new Primitive.Path(Scaled(state.Grip, held, state.Component, state.Value)),
            along: static (state, held) => new Primitive.Ruler(held.Rail, [new Graduation(1d, 1, state.Component.Format) { Marks = [state.Value] }]) { Drawn = Some((state.Value, state.Value)), Labeled = false });

    // --- [MAPS]

    private static Option<(Scalar Low, Scalar High)> Bounded(NumberRange range)
        => range.Low > double.MinValue && range.High < double.MaxValue ? Some<(Scalar Low, Scalar High)>((range.Low, range.High)) : None;

    private static Scalar Mapped(Motion motion, MeasureComponent component, Scalar value)
        => motion.Spans.Head.Map(span => span.From + ((span.To - span.From) * Fraction(component, value))).IfNone(value);

    private static Scalar Fraction(MeasureComponent component, Scalar value)
        => component.Range.Scale == NumberScale.Logarithmic
            ? (value / component.Range.Low).Logarithm(component.Range.High / component.Range.Low)
            : (value - component.Range.Low) / (component.Range.High - component.Range.Low);

    private static Place Center(Motion.Rotate rotation) => rotation.Origin.IfNone((Place)rotation.Plane.Origin);

    private static Scalar Radius(Part grip, Motion.Rotate rotation) => Place.Of(grip).Distance(Center(rotation));

    private static Place Scaled(Part grip, Motion.Scale scale, MeasureComponent component, Scalar value)
        => ((Place)scale.Plane.Origin).Toward(Place.Of(grip), Mapped(scale, component, value) / Mapped(scale, component, scale.By[0]));

    private static Place Displaced(Plane plane, Axes axes, Scalar displacement)
        => Place.On(plane, axes == Axes.X ? displacement : 0d, axes == Axes.Y ? displacement : 0d, axes == Axes.Z ? displacement : 0d);

    private static Plane Turned(Plane plane, Axes axes)
        => axes == Axes.X ? new Plane(plane.Origin, plane.YAxis, plane.ZAxis) : axes == Axes.Y ? new Plane(plane.Origin, plane.ZAxis, plane.XAxis) : plane;

    private static bool Lined(Motion motion)
        => motion.Switch(translate: static held => uint.IsPow2(held.Axes.Mask), rotate: static held => uint.IsPow2(held.Axes.Mask), scale: static _ => true, along: static _ => true);

    private static Plane PlaneOf(Motion motion)
        => motion.Switch(translate: static held => held.Plane, rotate: static held => held.Plane, scale: static held => held.Plane, along: static _ => Plane.WorldXY);

    private static bool Discrete(Property property)
        => property.Measure.Components.Head.Exists(static component => component.Format is ValueFormat.Item || component.Range.Decimals == Some(0));
}
