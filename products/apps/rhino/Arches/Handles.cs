using Rasm.Rhino;
using Rasm.Rhino.Commands;
using Rasm.Rhino.Document.Units;
using Rasm.Rhino.UI.Numeric;
using Rasm.Rhino.Widgets;

namespace Arches;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ArchHandles {

    // --- [DEFINITIONS]

    public static Widget Of(WidgetState<ArchState> arch) {
        Tolerances tolerances = arch.Tolerances.Tolerances;
        double resolution = Quantities.As(arch.Tolerances.Resolution, arch.Tolerances.LengthUnit);
        Plane frame = arch.Value.Span.Frame;
        Plane side = arch.Value.Frame.Plane;
        Arch kind = arch.Value.Choice.Type;
        WidgetState<ArchState> fitted = arch.Zoom(static held => held, (_, next) =>
            next.Form == ArchForm.Body ? next.Intrados(tolerances).Fits(next.Span.Baseline.Length, next.Body.Rings).Map(_ => next) : next);
        Parameter<Arch> type = fitted.Parameter(nameof(ArchChoice.Type), Measures.Choice(toSeq(Arch.Items), static held => held.Caption), static held => held.Choice.Type,
            static (held, picked) => held with { Choice = ArchChoice.First(picked) });
        Parameter<Point3d> start = fitted.Parameter(nameof(ArchSpan.Start), Measures.Point, static held => held.Span.Start,
            static (held, at) => ArchSpan.Validated(at, held.Span.End, held.Span.Normal).Map(span => held with { Span = span }));
        Parameter<Point3d> end = fitted.Parameter(nameof(ArchSpan.End), Measures.Point, static held => held.Span.End,
            static (held, at) => ArchSpan.Validated(held.Span.Start, at, held.Span.Normal).Map(span => held with { Span = span }));
        Parameter<double> rise = fitted.Parameter(nameof(ArchState.Rise), Measures.Length(arch.Value.Rises(tolerances.Absolute) switch { var rises => Lengths(resolution, rises.T0, rises.T1) }),
            static held => double.Abs(held.Rise), (held, value) => held.Risen(tolerances, double.CopySign(value, held.Rise)));
        Parameter<ArchForm> form = fitted.Parameter(nameof(ArchState.Form), Measures.Choice(toSeq(ArchForm.Items), static held => held.Key), static held => held.Form, static (held, chosen) => held with { Form = chosen });
        Option<Parameter<ArchCrown>> crown = toSeq(kind.Crowns) switch {
            { Count: > 1 } crowns => Some(fitted.Parameter(nameof(ArchChoice.Crown), Measures.Choice(crowns, static held => held.Key), static held => held.Choice.Crown,
                static (held, chosen) => ArchChoice.Validated(held.Choice.Type, chosen, held.Choice.Lobes).Map(choice => held with { Choice = choice }))),
            _ => None,
        };
        Option<Parameter<int>> lobes = toSeq(kind.Lobes) switch {
            { Count: > 1 } counts => Some(fitted.Parameter(nameof(ArchChoice.Lobes), Measures.Choice(counts, static count => count.ToString(LocalText.Culture)), static held => held.Choice.Lobes,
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
            + Handles.Ring(Grip(arch.Refused, atCrown) with { Step = Some<Parameter>(type) })
            + (arch.Value.Form == ArchForm.Body
                ? Body(fitted.Zoom(static held => held.Body, static (held, body) => held with { Body = body }), arch.Refused, resolution, frame, side, atCrown, rows)
                : new Panel(rows))
            + (arch.Held ? Built(tolerances, arch.Value) : Widget.Empty);
    }

    public static Part Built(Tolerances tolerances, ArchState arch) => new(new Primitive.Built(arch.Form.Geometry(tolerances, arch))) { Role = WidgetRole.Preview };

    private static Widget Body(WidgetState<ArchBody> state, Option<Error> refused, double resolution, Plane frame, Plane side, Motion atCrown, Seq<PanelRow> rows) {
        Parameter<int> voussoirs = state.Parameter(nameof(ArchBody.Voussoirs), Measures.Count(new NumberRange(1d, 99d) { Step = state.Value.Keystone.IsSome ? 2d : 1d, Origin = 1d }), static body => body.Voussoirs,
            static (body, count) => ArchBody.Validated(body.Ring, body.Depth, count, body.Keystone));
        Parameter<double> ring = state.Parameter(nameof(ArchBody.Ring), Measures.Length(Lengths(resolution, resolution, double.MaxValue)), static body => body.Ring,
            static (body, value) => ArchBody.Validated(value, body.Depth, body.Voussoirs, body.Keystone));
        Parameter<double> depth = state.Parameter(nameof(ArchBody.Depth), Measures.Length(Lengths(resolution, double.MinValue, double.MaxValue)), static body => body.Depth,
            static (body, value) => ArchBody.Validated(body.Ring, value, body.Voussoirs, body.Keystone));
        Parameter<bool> keyed = state.Parameter(nameof(Keystone), Measures.Flag(LabelPair.NoYes.Off, LabelPair.NoYes.On), static body => body.Keystone.IsSome,
            static (body, held) => ArchBody.Validated(body.Ring, body.Depth, body.Voussoirs, held ? body.Keystone | Some(Keystone.Create(1d, 0d)) : None));
        Option<WidgetState<Keystone>> keystone = state.Maybe(static body => body.Keystone, static (body, held) => ArchBody.Validated(body.Ring, body.Depth, body.Voussoirs, held));
        Option<Parameter<double>> projection = keystone.Map(held => held.Parameter(nameof(Keystone.Projection), Measures.Length(Lengths(resolution, 0d, double.MaxValue)), static stone => stone.Projection,
            static (stone, value) => Keystone.Validated(stone.Width, value)));
        Option<Parameter<double>> width = keystone.Map(static held => held.Parameter(nameof(Keystone.Width),
            Measures.Number(new NumberRange(0.5d, 2d) { Scale = NumberScale.Logarithmic, Rest = 1d }, new ValueFormat.Number { Suffix = "×" }), static stone => stone.Width,
            static (stone, value) => Keystone.Validated(value, stone.Projection)));
        return (Handles.Ring(Grip(refused, new Motion.Translate(ring, side, Axes.Y)) with { Step = Some<Parameter>(voussoirs) })
                + Handles.Ring(Grip(refused, new Motion.Translate(depth, frame, Axes.Z)))).Under(atCrown)
            + projection.Map(held => Handles.Ring(Grip(refused, new Motion.Translate(held, side, Axes.Y))).Under(atCrown, new Motion.Translate(ring, side, Axes.Y))).IfNone(Widget.Empty)
            + new Panel(rows + Seq(Row(voussoirs, Fields.Bar(voussoirs)), Row(keyed, Fields.Check(keyed).Cons(width.Map(Fields.Bar).ToSeq()))));
    }

    // --- [PARTS]

    private static Widget Spanned(Option<Error> refused, Parameter<Point3d> at, Plane frame) =>
        Handles.Ring(Grip(refused, new Drag(new Motion.Translate(at, Plane.WorldXY, Axes.XYZ)) { Constraint = Some<DragConstraint>(new DragConstraint.OnPlane(frame)) }));

    private static Part Grip(Option<Error> refused, Drag drag) => Handles.Grip(drag) switch { var grip => grip with { Readout = refused.Map(Reason) | grip.Readout } };

    private static PanelRow Row(Parameter parameter, params Seq<PanelField> fields) => new(fields) { Caption = parameter.Caption };

    private static NumberRange Lengths(double resolution, double low, double high) => new(low, high) { Step = resolution, Origin = 0d };

    private static Reading Reason(Error error) =>
        error.Filter<Fault<ArchReason>>().Head is Fault<ArchReason> { Reason.Case: ArchReason reason } ? reason.Message : error.Message;
}
