using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.UI.Numeric;
using Rasm.RhinoCommon.Widgets;

namespace Arches;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ArchHandles {

    // --- [DEFINITIONS]

    public static Widget Of(WidgetState<ArchState> arch) {
        Tolerances tolerances = arch.Tolerances.Tolerances;
        double resolution = Quantities.As(arch.Tolerances.Resolution.Length, arch.Tolerances.LengthUnit);
        Plane frame = arch.Value.Span.Frame;
        Plane side = arch.Value.Frame.Plane;
        Arch kind = arch.Value.Choice.Type;
        WidgetState<ArchState> fitted = arch.Zoom(static held => held, (_, next) =>
            next.Form == ArchForm.Body ? next.Intrados(tolerances).Fits(next.Span.Baseline.Length, next.Body).Map(_ => next) : next);
        Property<Arch> type = fitted.Property(nameof(ArchChoice.Type), Measure.Choice(toSeq(Arch.Items), static held => held.Caption), static held => held.Choice.Type,
            static (held, picked) => held with { Choice = ArchChoice.First(picked) });
        Property<Point3d> start = fitted.Property(nameof(ArchSpan.Start), Measure.Point, static held => held.Span.Start,
            static (held, at) => ArchSpan.Validated(at, held.Span.End, held.Span.Normal).Map(span => held with { Span = span }));
        Property<Point3d> end = fitted.Property(nameof(ArchSpan.End), Measure.Point, static held => held.Span.End,
            static (held, at) => ArchSpan.Validated(held.Span.Start, at, held.Span.Normal).Map(span => held with { Span = span }));
        Property<double> rise = fitted.Property(nameof(ArchState.Rise), Measure.Length(arch.Value.Rises(tolerances.Absolute) switch { var rises => Lengths(resolution, rises.T0, rises.T1) }),
            static held => double.Abs(held.Rise), (held, value) => held.Risen(tolerances, double.CopySign(value, held.Rise)));
        Property<ArchForm> form = fitted.Property(nameof(ArchState.Form), Measure.Choice(toSeq(ArchForm.Items), static held => held.Key), static held => held.Form, static (held, chosen) => held with { Form = chosen });
        Option<Property<ArchCrown>> crown = toSeq(kind.Crowns) switch {
            { Count: > 1 } crowns => Some(fitted.Property(nameof(ArchChoice.Crown), Measure.Choice(crowns, static held => held.Key), static held => held.Choice.Crown,
                static (held, chosen) => ArchChoice.Validated(held.Choice.Type, chosen, held.Choice.Lobes).Map(choice => held with { Choice = choice }))),
            _ => None,
        };
        Option<Property<int>> lobes = toSeq(kind.Lobes) switch {
            { Count: > 1 } counts => Some(fitted.Property(nameof(ArchChoice.Lobes), Measure.Choice(counts, static count => count.ToString(LocalText.Culture)), static held => held.Choice.Lobes,
                static (held, chosen) => ArchChoice.Validated(held.Choice.Type, held.Choice.Crown, chosen).Map(choice => held with { Choice = choice }))),
            _ => None,
        };
        Motion atCrown = new Motion.Translate(rise, side, Axes.Y);
        Seq<PanelRow> rows = (Seq(new PanelRow { Caption = nameof(Arch), Role = WidgetRole.Title }, Row(type, new PanelField.List(type)))
                + crown.Map(static held => Row(held, Fields.Segments(held))).ToSeq()
                + lobes.Map(static held => Row(held, Fields.Segments(held))).ToSeq())
            .Add(Row(form, Fields.Segments(form)));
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
            static (body, held) => ArchBody.Validated(body.Ring, body.Depth, body.Voussoirs, held ? body.Keystone | Some(Keystone.Create(1d, 0d)) : None));
        Option<WidgetState<Keystone>> keystone = state.Maybe(static body => body.Keystone, static (body, held) => ArchBody.Validated(body.Ring, body.Depth, body.Voussoirs, held));
        Option<Property<double>> projection = keystone.Map(held => held.Property(nameof(Keystone.Projection), Measure.Length(Lengths(resolution, 0d, double.MaxValue)), static stone => stone.Projection,
            static (stone, value) => Keystone.Validated(stone.Width, value)));
        Option<Property<double>> width = keystone.Map(static held => held.Property(nameof(Keystone.Width),
            Measure.Number(new NumberRange(0.5d, 2d) { Scale = NumberScale.Logarithmic, Rest = 1d }, new ValueFormat.Number { Suffix = "×" }), static stone => stone.Width,
            static (stone, value) => Keystone.Validated(value, stone.Projection)));
        return (Handles.Ring(Grip(refused, new Motion.Translate(ring, side, Axes.Y)) with { Step = Some<Property>(voussoirs) })
                + Handles.Ring(Grip(refused, new Motion.Translate(depth, frame, Axes.Z)))).Under(atCrown)
            + projection.Map(held => Handles.Ring(Grip(refused, new Motion.Translate(held, side, Axes.Y))).Under(atCrown, new Motion.Translate(ring, side, Axes.Y))).IfNone(Widget.Empty)
            + new Panel(rows + Seq(Row(voussoirs, Fields.Bar(voussoirs)), Row(keyed, Fields.Check(keyed).Cons(width.Map(Fields.Bar).ToSeq()))));
    }

    // --- [PARTS]

    private static Widget Spanned(Option<Error> refused, Property<Point3d> at, Plane frame)
        => Handles.Ring(Grip(refused, new Drag(new Motion.Translate(at, Plane.WorldXY, Axes.XYZ)) { Guide = new PointGuide { Constraint = new DragConstraint.OnPlane(frame) } }));

    private static Part Grip(Option<Error> refused, Drag drag) => Handles.Grip(drag) switch { var grip => grip with { Readout = refused.Map(Reason) | grip.Readout } };

    private static PanelRow Row(Property property, params Seq<PanelField> fields) => new(fields) { Caption = property.Caption };

    private static NumberRange Lengths(double resolution, double low, double high) => new(low, high) { Step = resolution, Origin = 0d };

    private static Readout Reason(Error error)
        => error.Filter<Fault<ArchReason>>().Head is Fault<ArchReason> { Reason.Case: ArchReason reason } ? reason.Message : error.Message;
}
