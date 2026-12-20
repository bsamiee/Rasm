using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets.Drawing;

public sealed record PlotPoint(ScalarPoint At, params Seq<(WidgetPart Target, Readout Caption)> Links);

public closed record PlotPicking {
    public sealed record Targets : PlotPicking;

    public sealed record Nearby : PlotPicking {
        public double Radius {
            get;
            init => field = Fault.Unless(value is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, value).Map(_ => value).ThrowIfFail();
        } = 40d;

        public bool TrackTargets { get; init; } = true;
    }
}

public sealed record ViewportPlot(PartFrame Frame, params Seq<PlotPoint> Points) {
    public PlotPicking Picking { get; init; } = new PlotPicking.Nearby();
    public Func<Scalar, Scalar> Emphasis { get; init; } = static distance => 1d - 0.5d * distance;
    public Option<WidgetStyle> Trace { get; init; }
    public Option<Func<WidgetPart, Scalar, WidgetPart>> Marker { get; init; }
    public Option<(Readout Idle, Func<Readout, WidgetPart> Draw)> Caption { get; init; }

    private readonly record struct Engagement(Scalar Active, Scalar Strength);

    public static (Vector2d Size, SKRect Body, Seq<Vector2d> Labels) Layout(SolvedTheme theme, Vector2d body, Vector2d padding, int after, double plotGap,
        params Seq<(Seq<Readout> Variants, WidgetStyle Style, double Gap)> rows) {
        Seq<(double Width, double Height, double Gap)> text = rows.Map(row => {
            Seq<SKSize> shapes = row.Variants.Map(caption => caption.Measured(theme, row.Style)).Strict();
            return (Width: (double)shapes.Map(static size => size.Width).Max(0f), Height: (double)shapes.Map(static size => size.Height).Max(0f), Gap: row.Gap);
        }).Strict();
        int slot = int.Clamp(after, 0, rows.Count);
        Seq<(double Width, double Height, double Gap)> tracks = text.Take(slot).Add((Width: body.X, Height: body.Y, Gap: plotGap)) + text.Skip(slot);
        Seq<double> advances = tracks.Scan(0d, static (total, row) => total + row.Gap + row.Height).Strict();
        double width = tracks.Map(static row => row.Width).Max(0d) + 2d * padding.X;
        double height = advances[^1] + 2d * padding.Y;
        double top = height / 2d - padding.Y;
        double plotTop = top - advances[slot] - plotGap;
        SKRect plot = new((float)(-body.X / 2d), (float)-plotTop, (float)(body.X / 2d), (float)(body.Y - plotTop));
        Seq<Vector2d> labels = tracks.Map((row, index) => (Origin: new Vector2d(padding.X - width / 2d, top - advances[index] - row.Gap), Index: index))
            .Filter(row => row.Index != slot).Map(static row => row.Origin);
        return (Size: new Vector2d(width, height), Body: plot, Labels: labels);
    }

    public Widget Draw(Func<PlotPoint, int, Scalar, Seq<WidgetPart>> marks) {
        Seq<(WidgetPart Target, Readout Caption)> links = toSeq(Points.Bind(static point => point.Links).DistinctBy(static link => link.Target.Identity)).Strict();
        (Seq<Engagement> states, Seq<WidgetPart> labels) = Picking switch {
            PlotPicking.Targets => OnTargets(links),
            PlotPicking.Nearby nearby => InRange(links, nearby),
        };
        HashMap<object, Scalar> strengths = toHashMap(links.Zip(states, static (link, state) => (link.Target.Identity, state.Strength)));
        Seq<WidgetPart> drawing = Points.Map((point, index) => marks(point, index,
            point.Links.Fold((Scalar)0d, (best, link) => best.Max(strengths.Find(link.Target.Identity).IfNone(0d)))))
            .Flatten().Map(part => part with { Frame = Frame }).Strict();
        Seq<WidgetPart> markers = Marker.Map(mark => links.Zip(states, (link, state) => mark(link.Target, state.Strength).While(state.Active))).IfNone([]);
        Seq<WidgetPart> trace = Trace.Filter(_ => Points.Count > 1).Map(style => new WidgetPart(new Primitive.Path(Points.Map(static point => point.At))) {
            Frame = Frame, Role = WidgetRole.Trace, Style = style,
        }).ToSeq();
        return new Widget(trace + drawing + markers + labels);
    }

    private (Seq<Engagement> States, Seq<WidgetPart> Labels) OnTargets(Seq<(WidgetPart Target, Readout Caption)> links) {
        Seq<Scalar> pointer = links.Map(static link => (Scalar)new Scalar.StateWeight(link.Target, WidgetStyleState.Hover, WidgetStyleState.Pressed)).Strict();
        Seq<Scalar> keyboard = links.Map(static link => link.Target.In(WidgetStyleState.Focused)).Strict();
        Scalar full = Emphasis(0d);
        Seq<Engagement> states = pointer.Zip(keyboard, (pointed, focused) => {
            Scalar active = pointed.Max(focused);
            return new Engagement(active, active * full);
        });
        Seq<WidgetPart> labels = Caption.Map(caption => {
            Scalar pointed = pointer.Fold((Scalar)0d, static (any, at) => any.Max(at));
            Scalar focused = keyboard.Fold((Scalar)0d, static (any, at) => any.Max(at));
            return Seq(
                caption.Draw(Linked(links, pointer, new Readout())).While(pointed) with { Frame = Frame },
                caption.Draw(Linked(links, keyboard, new Readout())).While((1d - pointed) * focused) with { Frame = Frame },
                caption.Draw(caption.Idle).While((1d - pointed) * (1d - focused)) with { Frame = Frame });
        }).IfNone([]);
        return (states, labels);
    }

    private (Seq<Engagement> States, Seq<WidgetPart> Labels) InRange(Seq<(WidgetPart Target, Readout Caption)> links, PlotPicking.Nearby picking) {
        WidgetPart origin = new() { Frame = Frame };
        double radius = picking.Radius;
        ILookup<object, Scalar> sites = Points.Bind(point => {
            Scalar distance = new Scalar.Proximity(origin) { At = point.At };
            return point.Links.Map(link => (link.Target.Identity, Distance: distance));
        }).ToLookup(static row => row.Identity, static row => row.Distance);
        Seq<Scalar> distances = links.Map(link => sites[link.Target.Identity].Aggregate(picking.TrackTargets ? new Scalar.Proximity(link.Target) : (Scalar)radius,
            static (nearest, distance) => nearest.Min(distance))).Strict();
        Seq<Scalar> nearer = distances.Scan((Scalar)radius, static (best, distance) => best.Min(distance)).Strict();
        Scalar nearest = nearer[^1];
        Seq<Scalar> focus = links.Map(static link => link.Target.In(WidgetStyleState.Focused)).Strict();
        Seq<Scalar> focused = focus.Scan((Scalar)0d, static (any, at) => any.Max(at)).Strict();
        Seq<Engagement> states = distances.Map((distance, index) => {
            Scalar pointer = (distance < nearer[index]) * (1d - (nearest < distance));
            Scalar keyboard = (nearest >= radius) * focus[index] * (1d - focused[index]);
            return new Engagement(pointer + keyboard, pointer * Emphasis((distance / radius).Min(1d)) + keyboard * Emphasis(0d));
        }).Strict();
        Seq<WidgetPart> labels = Caption.Map(caption => {
            Readout idle = caption.Idle.Shown((nearest >= radius) * (1d - focused[^1]));
            return caption.Draw(Linked(links, states.Map(static state => state.Active), idle)) with { Frame = Frame };
        }).ToSeq();
        return (states, Seq(origin) + labels);
    }

    private static Readout Linked(Seq<(WidgetPart Target, Readout Caption)> links, Seq<Scalar> active, Readout idle)
        => links.Zip(active, static (link, shown) => link.Caption.Shown(shown)).Fold(idle, static (line, context) => line + context);
}
