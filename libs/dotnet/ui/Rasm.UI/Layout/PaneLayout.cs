using System.Globalization;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Hosting;
using Rasm.UI.Interfaces;
using Rasm.UI.Styling;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.UI.Layout;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Stage(SKRect Bounds, float Scale) {
    public Option<(UnitPoint Edge, SKRect Frame)> Panel { get; init; }
    public Seq<StageRegion> Regions { get; init; }
    public HashMap<Key, SKPoint> Targets { get; init; }
    public bool Moving { get; init; }
    public bool Window { get; init; }
    public Activity Activity { get; init; } = Activity.Active;

    public Option<SKRect> Detached(Option<Key> region) => region.Bind(key => Regions.Find(held => held.Key == key)).Bind(static held => held.Window);
}

public sealed record StageRegion(Key Key, SKRect Frame) {
    public Seq<SKRect> Occupied { get; init; }
    public Option<(Unicolour Darkest, Unicolour Lightest)> Beneath { get; init; }
    public Option<SKRect> Window { get; init; }
}

[SmartEnum]
public sealed partial class Activity {
    public static readonly Activity Active = new();
    public static readonly Activity Inactive = new();
    public static readonly Activity Hidden = new();
}

[SmartEnum]
public sealed partial class Side {
    public static readonly Side Near = new(PhysicalAxis.Horizontal);
    public static readonly Side Far = new(PhysicalAxis.Horizontal);
    public static readonly Side Top = new(PhysicalAxis.Vertical);
    public static readonly Side Bottom = new(PhysicalAxis.Vertical);

    public PhysicalAxis Axis { get; }

    public Side Opposite => Map(near: Far, far: Near, top: Bottom, bottom: Top);

    internal float Share(Stage stage, CultureInfo culture)
        => Switch(
            stage.Panel.Map(static panel => (float)panel.Edge.X).Filter(static edge => edge is 0f or 1f).IfNone(culture.TextInfo.IsRightToLeft ? 0f : 1f),
            near: static near => near,
            far: static near => 1f - near,
            top: static _ => 0f,
            bottom: static _ => 1f);
}

internal sealed record PaneAsk(Key Pane, Place Place, Tier Tier, Sizing Width, Func<float, SKSize> Fitted) {
    internal Option<SKRect> Source { get; init; }
    internal Option<Key> Region { get; init; }
    internal UnitPoint Side { get; init; } = UnitPoint.Bottom;
    internal bool Flips { get; init; } = true;
    internal Gap Gap { get; init; } = Gap.Row;
    internal Option<UnitPoint> Moved { get; init; }
}

internal sealed record PaneFrame(Key Pane, SKRect Frame, PanePlane Plane, Side Nearest) {
    internal Option<Key> Region { get; init; }
    internal SKRect Room { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PaneLayout {
    internal static (Seq<PaneFrame> Frames, HashMap<Key, Error> Closed) Of(Stage stage, SolvedTheme theme, CultureInfo culture, Seq<PaneAsk> asks) {
        float margin = theme.Points(Gap.Float);
        float near = Side.Near.Share(stage, culture);
        SKRect inner = SKRect.Inflate(stage.Bounds, -margin, -margin);
        (float strip, HashMap<Key, PaneFrame> anchored) = asks.Filter(static ask => ask.Place is Place.Panel or Place.Beside { Source.IsNone: true }).Fold(
            (Strip: 0f, Laid: HashMap<Key, PaneFrame>()),
            (held, ask) => stage.Panel.Filter(_ => ask.Place is Place.Panel)
                .Map(panel => held with { Laid = held.Laid.Add(ask.Pane, new PaneFrame(ask.Pane, panel.Frame, PanePlane.Docked, Side.Near)) })
                .IfNone(() => Sized(ask, theme, inner.Width - held.Strip, inner.Height)
                    .Map(size => SKRect.Create(new SKPoint(float.Lerp(inner.Left + held.Strip, inner.Right - held.Strip - size.Width, near), inner.Top), size))
                    .Map(frame => (Strip: held.Strip + frame.Width + margin, Laid: held.Laid.Add(ask.Pane, new PaneFrame(ask.Pane, frame, PanePlane.Above, Side.Near))))
                    .IfNone(held)));
        SKRect room = new(inner.Left + strip * (1f - near), inner.Top, inner.Right - strip * near, inner.Bottom);
        Seq<(Option<Key> Region, SKRect Room, Seq<SKRect> Occupied)> whole = [(None, room, stage.Regions.Filter(static region => region.Window.IsNone).Bind(static region => region.Occupied))];
        Seq<(Option<Key> Region, SKRect Room, Seq<SKRect> Occupied)> each = stage.Regions
            .Map(region => (Region: Some(region.Key), Room: SKRect.Intersect(SKRect.Inflate(region.Frame, -margin, -margin), region.Window.Map(window => SKRect.Inflate(window, -margin, -margin)).IfNone(room)),
                region.Occupied)).Strict();
        HashMap<Key, Seq<PaneFrame>> floated = asks
            .Bind(ask => ask.Place switch {
                Place.Floating floating => floating.Region.Map(stage: whole, active: each.Head.Map(static first => Seq(first)).IfNone(whole), each: each)
                    .Map(target => (Ask: ask, Floating: floating, Target: target)),
                Place.Panel or Place.Beside or Place.Pointer or Place.Modal => [],
            })
            .Fold(
                (Stacked: HashMap<(UnitPoint At, Option<Key> Region), float>(), Laid: HashMap<Key, Seq<PaneFrame>>()),
                (state, row) => (
                    from size in Sized(row.Ask, theme, row.Target.Room.Width, row.Target.Room.Height)
                    let at = row.Ask.Moved.Filter(_ => row.Floating.Movable).IfNone(row.Floating.At)
                    let offset = state.Stacked.Find((at, row.Target.Region)).IfNone(0f)
                    let rise = (float)at.Y switch { > 0.5f => -1f, _ => 1f }
                    let placed = SKRect.Create(row.Target.Room.Left + (row.Target.Room.Width - size.Width) * (float)at.X,
                        row.Target.Room.Top + (row.Target.Room.Height - size.Height) * (float)at.Y + rise * offset, size.Width, size.Height)
                    let cleared = toSeq(row.Target.Occupied.OrderBy(occupied => rise * occupied.Top)).Fold(placed, (moved, occupied) => (moved.IntersectsWith(occupied), rise) switch {
                        (true, < 0f) => SKRect.Create(moved.Left, occupied.Top - margin - moved.Height, moved.Width, moved.Height),
                        (true, _) => SKRect.Create(moved.Left, occupied.Bottom + margin, moved.Width, moved.Height),
                        (false, _) => moved,
                    })
                    let frame = SKRect.Create(
                        float.Clamp(cleared.Left, row.Target.Room.Left, float.Max(row.Target.Room.Left, row.Target.Room.Right - size.Width)),
                        float.Clamp(cleared.Top, row.Target.Room.Top, float.Max(row.Target.Room.Top, row.Target.Room.Bottom - size.Height)), size.Width, size.Height)
                    let pane = new PaneFrame(row.Ask.Pane, frame, PanePlane.Above, Nearest(frame, stage.Detached(row.Target.Region).IfNone(stage.Bounds), stage, culture)) {
                        Region = row.Target.Region,
                        Room = row.Target.Room,
                    }
                    select (Stacked: state.Stacked.AddOrUpdate((at, row.Target.Region), offset + size.Height + margin), Laid: state.Laid.AddOrUpdate(row.Ask.Pane, frames => frames.Add(pane), Seq(pane))))
                    .IfNone(state)).Laid;
        Seq<(Key Pane, Option<Seq<PaneFrame>> Laid)> laid = asks.Map(ask => (ask.Pane, ask.Place switch {
            Place.Panel or Place.Beside { Source.IsNone: true } => anchored.Find(ask.Pane).Map(static frame => Seq(frame)),
            Place.Beside => Beside(stage, theme, culture, ask).Map(static frame => Seq(frame)),
            Place.Floating => floated.Find(ask.Pane),
            Place.Pointer => Beside(stage, theme, culture, ask with { Side = new(Fraction.MaxValue, Fraction.MaxValue), Flips = true }).Map(static frame => Seq(frame)),
            Place.Modal => Sized(ask, theme, inner.Width, inner.Height)
                .Map(size => SKRect.Create(stage.Bounds.MidX - size.Width / 2f, stage.Bounds.MidY - size.Height / 2f, size.Width, size.Height))
                .Map(frame => Seq(new PaneFrame(ask.Pane, frame, PanePlane.Above, Nearest(frame, stage.Bounds, stage, culture)))),
        })).Strict();
        return (laid.Bind(static held => held.Laid.ToSeq().Flatten()), toHashMap(laid.Filter(static held => held.Laid.IsNone).Map(static held => (held.Pane, (Error)Fault.Of(UIReason.Unfit, held.Pane)))));
    }

    private static Option<PaneFrame> Beside(Stage stage, SolvedTheme theme, CultureInfo culture, PaneAsk ask) {
        float margin = theme.Points(Gap.Float);
        Option<SKRect> detached = stage.Detached(ask.Region);
        SKRect bounds = detached.IfNone(stage.Bounds);
        SKRect source = ask.Source.IfNone(SKRect.Create(bounds.MidX, bounds.MidY, 0f, 0f));
        Option<SKRect> docked = stage.Panel.Map(static panel => panel.Frame).Filter(frame => detached.IsNone && frame.Contains(source));
        SKRect area = SKRect.Inflate(docked.Map(frame => SKRect.Union(bounds, frame)).IfNone(bounds), -margin, -margin);
        Option<Key> target = ask.Place switch {
            Place.Beside { Source: var key } => key.Filter(stage.Targets.ContainsKey),
            Place.Panel or Place.Floating or Place.Pointer or Place.Modal => None,
        };
        return Sized(ask, theme, area.Width, area.Height)
            .Map(size => SKRect.Create(new SKPoint(
                Start(PhysicalAxis.Horizontal, ask, source, size, area, theme.Points(ask.Gap), culture.TextInfo.IsRightToLeft ? 1f : 0f),
                Start(PhysicalAxis.Vertical, ask, source, size, area, theme.Points(ask.Gap), 0f)), size))
            .Map(frame => new PaneFrame(ask.Pane, frame, (target.IsSome, docked.Exists(panel => !panel.Contains(frame))) switch {
                (true, _) => PanePlane.Framed,
                (false, true) => PanePlane.Window,
                (false, false) => PanePlane.Above,
            }, Nearest(frame, bounds, stage, culture)) { Region = target || ask.Region });
    }

    private static float Start(PhysicalAxis axis, PaneAsk ask, SKRect source, SKSize size, SKRect area, float gap, float align) {
        float extent = axis.Of(size);
        float low = axis.Of(source.Location);
        float high = axis.End(source);
        float least = axis.Of(area.Location);
        float most = float.Max(least, axis.End(area) - extent);
        Seq<float> starts = axis.Of(ask.Side) switch {
            0f => [low - gap - extent, high + gap],
            1f => [high + gap, low - gap - extent],
            _ => [low + align * (high - low - extent)],
        };
        return float.Clamp((ask.Flips ? starts : starts.Take(1)).Find(start => start >= least && start <= most).IfNone(starts[0]), least, most);
    }

    private static Option<SKSize> Sized(PaneAsk ask, SolvedTheme theme, float room, float tall)
        => (room, tall) switch {
            ( > 0f, > 0f) when ask.Fitted(room) is var natural && float.Min(room, ask.Width.Stretches switch {
                true => ask.Width.Limits.Clamped(room, theme),
                false => ask.Width.Based(natural.Width, room, theme),
            }) is var width
                => new SKSize(width, float.Min(tall, natural.Width.CompareTo(width) switch {
                    0 => natural.Height,
                    _ => ask.Fitted(width).Height,
                })),
            _ => None,
        };

    private static Side Nearest(SKRect frame, SKRect bounds, Stage stage, CultureInfo culture)
        => toSeq(Side.Items).Map(side => (Side: side, Distance: MathF.Abs(side.Axis.Of(bounds.Location) + side.Share(stage, culture) * side.Axis.Of(bounds.Size) - side.Axis.Of(new SKPoint(frame.MidX, frame.MidY)))))
            .MinBy(static held => held.Distance).Side;
}
