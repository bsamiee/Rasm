using System.ComponentModel;
using Rasm.RhinoCommon.Documents;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Chart that stands in a view. Its points light up with the parts they are linked to, and those parts with them")]
public sealed record ViewportPlot(PartFrame Frame, params Seq<(ScalarPoint At, Seq<(WidgetPart Target, Readout Caption)> Links)> Points) {
    private readonly record struct Engagement(Scalar Active, Scalar Strength);

    [Description("How near the pointer comes to a point to light it, in points, and whether nearness to a linked part counts as well. None lights a point only while the pointer is on its part")]
    public Option<(double Radius, bool TrackTargets)> Nearby {
        get;
        init => field = value.Map(static near => Fault.Unless(near.Radius is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, near.Radius).Map(_ => near).ThrowIfFail());
    } = (40d, true);

    [Description("Strength of a lit point, by the distance of the pointer from 0 to 1")]
    public Func<Scalar, Scalar> Emphasis { get; init; } = static distance => 1d - 0.5d * distance;
    public Option<WidgetStyle> Trace { get; init; }
    public Option<Func<WidgetPart, Scalar, WidgetPart>> Marker { get; init; }
    public Option<(Readout Idle, Func<Readout, WidgetPart> Draw)> Caption { get; init; }

    public static (Vector2d Size, SKRect Body, Seq<Vector2d> Labels) Layout(SolvedTheme theme, Vector2d body, Vector2d padding, int after, double plotGap,
        params Seq<(Seq<Readout> Variants, WidgetStyle Style, double Gap)> rows) {
        Seq<(double Width, double Height, double Gap, double Overhang, double Rise)> text = rows.Map(row => {
            SKRect bounds = row.Variants.Fold(SKRect.Empty, (box, caption) => SKRect.Union(box, caption.Measure(theme, row.Style).Bounds));
            return (Width: (double)bounds.Width, Height: (double)bounds.Height, row.Gap, Overhang: -(double)bounds.Left, Rise: -(double)bounds.Top);
        }).Strict();
        int slot = int.Clamp(after, 0, rows.Count);
        Seq<(double Width, double Height, double Gap, double Overhang, double Rise)> tracks = text.Take(slot).Add((Width: body.X, Height: body.Y, Gap: plotGap, Overhang: 0d, Rise: 0d)) + text.Skip(slot);
        Seq<double> advances = tracks.Scan(0d, static (total, row) => total + row.Gap + row.Height).Strict();
        double width = tracks.Map(static row => row.Width).Max(0d) + 2d * padding.X;
        double height = advances[^1] + 2d * padding.Y;
        double top = height / 2d - padding.Y;
        double plotTop = top - advances[slot] - plotGap;
        SKRect plot = new((float)(-body.X / 2d), (float)-plotTop, (float)(body.X / 2d), (float)(body.Y - plotTop));
        Seq<Vector2d> labels = tracks.Map((row, index) => (Origin: new Vector2d(padding.X - width / 2d + row.Overhang, top - advances[index] - row.Gap - row.Rise), Index: index))
            .Filter(row => row.Index != slot).Map(static row => row.Origin);
        return (Size: new Vector2d(width, height), Body: plot, Labels: labels);
    }

    [Description("Draws each point from its place, its index and how strongly it is lit, from 0 to 1")]
    public Widget Draw(Func<ScalarPoint, int, Scalar, Seq<WidgetPart>> marks) {
        Seq<(WidgetPart Target, Readout Caption)> links = toSeq(Points.Bind(static point => point.Links).DistinctBy(static link => link.Target.Identity)).Strict();
        (Seq<Engagement> states, Seq<WidgetPart> labels) = Nearby.Match(Some: near => InRange(links, near.Radius, near.TrackTargets), None: () => OnTargets(links));
        HashMap<object, Scalar> strengths = toHashMap(links.Zip(states, static (link, state) => (link.Target.Identity, state.Strength)));
        Seq<WidgetPart> drawing = Points.Map((point, index) => marks(point.At, index,
            point.Links.Fold((Scalar)0d, (best, link) => best.Max(strengths.Find(link.Target.Identity).IfNone(0d)))))
            .Flatten().Map(part => part with { Frame = Frame }).Strict();
        Seq<WidgetPart> markers = Marker.Map(mark => links.Zip(states, (link, state) => mark(link.Target, state.Strength).While(state.Active))).IfNone([]);
        Seq<WidgetPart> trace = Trace.Filter(_ => Points.Count > 1).Map(style => new WidgetPart(new Primitive.Path(Points.Map(static point => point.At))) {
            Frame = Frame, Role = WidgetRole.Trace, Style = style,
        }).ToSeq();
        return new Widget(trace + drawing + markers + labels);
    }

    private (Seq<Engagement> States, Seq<WidgetPart> Labels) OnTargets(Seq<(WidgetPart Target, Readout Caption)> links) {
        Seq<Scalar> pointer = links.Map(static link => link.Target.Eased(WidgetStyleState.Hover, WidgetStyleState.Pressed)).Strict();
        Seq<Scalar> keyboard = links.Map(static link => link.Target.In(WidgetStyleState.Focused)).Strict();
        Scalar full = Emphasis(0d);
        Seq<Engagement> states = pointer.Zip(keyboard, (pointed, focused) => {
            Scalar active = pointed.Max(focused);
            return new Engagement(active, active * full);
        });
        Scalar pointed = Any(pointer);
        Scalar focused = Any(keyboard);
        return (states, Captions(idle => [
            (Linked(links, pointer, new Readout()), pointed),
            (Linked(links, keyboard, new Readout()), (1d - pointed) * focused),
            (idle, (1d - pointed) * (1d - focused)),
        ]));
    }

    private (Seq<Engagement> States, Seq<WidgetPart> Labels) InRange(Seq<(WidgetPart Target, Readout Caption)> links, double radius, bool tracked) {
        WidgetPart origin = new() { Frame = Frame };
        ILookup<object, Scalar> sites = Points.Bind(point => {
            Scalar distance = origin.PointerDistance(point.At);
            return point.Links.Map(link => (link.Target.Identity, Distance: distance));
        }).ToLookup(static row => row.Identity, static row => row.Distance);
        Seq<Scalar> distances = links.Map(link => sites[link.Target.Identity].Aggregate(tracked ? link.Target.PointerDistance() : radius,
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
        return (states, Seq(origin) + Captions(idle => [(Linked(links, states.Map(static state => state.Active),
            idle.Shown((nearest >= radius) * (1d - focused[^1]))), 1d)]));
    }

    private Seq<WidgetPart> Captions(Func<Readout, Seq<(Readout Text, Scalar Active)>> contents)
        => Caption.Map(caption => contents(caption.Idle).Map(row => caption.Draw(row.Text).While(row.Active) with { Frame = Frame })).IfNone([]);

    private static Scalar Any(Seq<Scalar> states) => states.Fold((Scalar)0d, static (active, state) => active.Max(state));

    private static Readout Linked(Seq<(WidgetPart Target, Readout Caption)> links, Seq<Scalar> active, Readout idle)
        => links.Zip(active, static (link, shown) => link.Caption.Shown(shown)).Fold(idle, static (line, context) => line + context);
}
