using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.UI.Numeric;
using Rasm.RhinoCommon.Widgets;

namespace Arches;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ArchHandles {

    // --- [MEASURES]

    private static readonly Measure<Arch> s_type = Measure.Choice(toSeq(Arch.Items), static held => held.Caption);
    private static readonly Measure<ArchForm> s_form = Measure.Choice(toSeq(ArchForm.Items), static held => held.Key);
    private static readonly Measure<double> s_width = Measure.Number(new NumberRange(0.5d, 2d) { Scale = NumberScale.Logarithmic, Rest = 1d }, new ValueFormat.Number { Suffix = "×" });

    // --- [DEFINITIONS]

    public static Widget Of(WidgetState<ArchState> arch) {
        Tolerances tolerances = arch.Tolerances.Tolerances;
        double resolution = Quantities.As(arch.Tolerances.Resolution.Length, arch.Tolerances.LengthUnit);
        Plane frame = arch.Value.Span.Frame;
        Plane side = arch.Value.Frame.Plane;
        Interval rises = arch.Value.Rises(tolerances.Absolute);
        WidgetState<ArchState> fitted = arch.Zoom(static held => held, (_, next) =>
            next.Form == ArchForm.Body ? next.Intrados(tolerances).Fits(next.Span.Baseline.Length, next.Body).Map(_ => next) : next);
        Property<Arch> type = fitted.Property(nameof(ArchChoice.Type), s_type, static held => held.Choice.Type, static (held, picked) => held with { Choice = ArchChoice.First(picked) });
        Property<Point3d> start = fitted.Property(nameof(ArchSpan.Start), Measure.Point, static held => held.Span.Start,
            static (held, at) => ArchSpan.Validated(at, held.Span.End, held.Span.Normal).Map(span => held with { Span = span }));
        Property<Point3d> end = fitted.Property(nameof(ArchSpan.End), Measure.Point, static held => held.Span.End,
            static (held, at) => ArchSpan.Validated(held.Span.Start, at, held.Span.Normal).Map(span => held with { Span = span }));
        Property<double> rise = fitted.Property(nameof(ArchState.Rise), Measure.Length(Lengths(resolution, rises.T0, rises.T1)),
            static held => double.Abs(held.Rise), (held, value) => held.Risen(tolerances, double.CopySign(value, held.Rise)));
        Property<ArchForm> form = fitted.Property(nameof(ArchState.Form), s_form, static held => held.Form, static (held, chosen) => held with { Form = chosen });
        Motion atCrown = new Motion.Translate(rise, side, Axes.Y);
        Seq<PanelRow> rows = Seq(new PanelRow { Caption = nameof(Arch), Role = WidgetRole.Title }, Row(type, new PanelField.List(type)))
            + Varied(fitted, ArchChoice.Crowns, static crown => crown.Key)
            + Varied(fitted, ArchChoice.LobeCounts, static count => count.ToString(LocalText.Culture))
            + Seq(Row(form, Fields.Segments(form)));
        return new Part(new Primitive.Path(start, end)) { Role = WidgetRole.Guide }
            + Spanned(arch.Refused, start, frame)
            + Spanned(arch.Refused, end, frame)
            + Handles.Ring(Grip(arch.Refused, atCrown) with { Step = Some<Property>(type) })
            + (arch.Value.Form == ArchForm.Body
                ? Body(fitted.Zoom(static held => held.Body, static (held, body) => held with { Body = body }), arch.Refused, resolution, frame, side, atCrown, rows)
                : new Panel(rows))
            + (arch.Held ? Built(tolerances, arch.Value) : Widget.Empty);
    }

    public static Part Built(Tolerances tolerances, ArchState arch) => new(new Primitive.Built(arch.Form.Geometry(tolerances, arch))) { Role = WidgetRole.Preview };

    private static Widget Body(WidgetState<ArchBody> state, Option<Error> refused, double resolution, Plane frame, Plane side, Motion atCrown, Seq<PanelRow> rows) {
        Property<int> voussoirs = state.Property(nameof(ArchBody.Voussoirs), Measure.Count(new NumberRange(1d, 99d) { Step = state.Value.Keystone.IsSome ? 2d : 1d, Origin = 1d }), static body => body.Voussoirs,
            static (body, count) => ArchBody.Validated(body.Ring, body.Depth, count, body.Keystone));
        Property<double> ring = state.Property(nameof(ArchBody.Ring), Measure.Length(Lengths(resolution, resolution, double.MaxValue)), static body => body.Ring,
            static (body, value) => ArchBody.Validated(value, body.Depth, body.Voussoirs, body.Keystone));
        Property<double> depth = state.Property(nameof(ArchBody.Depth), Measure.Length(Lengths(resolution, double.MinValue, double.MaxValue)), static body => body.Depth,
            static (body, value) => ArchBody.Validated(body.Ring, value, body.Voussoirs, body.Keystone));
        Property<bool> keyed = state.Property(nameof(Keystone), Measure.Flag(LabelPair.NoYes.Off, LabelPair.NoYes.On), static body => body.Keystone.IsSome,
            static (body, held) => ArchBody.Validated(body.Ring, body.Depth, body.Voussoirs, held ? body.Keystone || Some(Keystone.Create(1d, 0d)) : None));
        Option<WidgetState<Keystone>> keystone = state.Maybe(static body => body.Keystone, static (body, held) => ArchBody.Validated(body.Ring, body.Depth, body.Voussoirs, held));
        Option<Property<double>> projection = keystone.Map(held => held.Property(nameof(Keystone.Projection), Measure.Length(Lengths(resolution, 0d, double.MaxValue)), static stone => stone.Projection,
            static (stone, value) => Keystone.Validated(stone.Width, value)));
        Option<Property<double>> width = keystone.Map(static held => held.Property(nameof(Keystone.Width), s_width, static stone => stone.Width, static (stone, value) => Keystone.Validated(value, stone.Projection)));
        return (Handles.Ring(Grip(refused, new Motion.Translate(ring, side, Axes.Y)) with { Step = Some<Property>(voussoirs) })
                + Handles.Ring(Grip(refused, new Motion.Translate(depth, frame, Axes.Z)))).Under(atCrown)
            + projection.Map(held => Handles.Ring(Grip(refused, new Motion.Translate(held, side, Axes.Y))).Under(atCrown, new Motion.Translate(ring, side, Axes.Y))).IfNone(Widget.Empty)
            + new Panel(rows + Seq(Row(voussoirs, Fields.Bar(voussoirs)), Row(keyed, Fields.Check(keyed).Cons(width.Map(Fields.Bar).ToSeq()))));
    }

    // --- [PARTS]

    private static Widget Spanned(Option<Error> refused, Property<Point3d> at, Plane frame)
        => Handles.Ring(Grip(refused, new Drag(new Motion.Translate(at, Plane.WorldXY, Axes.XYZ)) { Guide = new PointGuide { Constraint = new DragConstraint.OnPlane(frame) } }));

    private static Part Grip(Option<Error> refused, Drag drag) {
        Part grip = Handles.Grip(drag);
        return grip with { Readout = refused.Map(Reason) || grip.Readout };
    }

    private static Seq<PanelRow> Varied<T>(WidgetState<ArchState> state, ArchVariation<T> variation, Func<T, string> label) where T : notnull
        => variation.Several(state.Value.Choice).Map(offered => state.Property(variation.Caption, Measure.Choice(offered, label), held => variation.Held(held.Choice),
                (held, chosen) => variation.Chosen(held.Choice, chosen).Map(choice => held with { Choice = choice })))
            .Map(static held => Row(held, Fields.Segments(held))).ToSeq();

    private static PanelRow Row(Property property, params Seq<PanelField> fields) => new(fields) { Caption = property.Caption };

    private static NumberRange Lengths(double resolution, double low, double high) => new(low, high) { Step = resolution, Origin = 0d };

    private static Readout Reason(Error error)
        => error.Filter<Fault<ArchReason>>().Head is Fault<ArchReason> fault ? fault.Reason.Map(static reason => reason.Message).IfNone(fault.Message) : error.Message;
}
