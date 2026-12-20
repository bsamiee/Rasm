using System.Collections.Generic;
using System.Globalization;
using System.Numerics;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Hosting;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Presentation.Layout;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Stage(SKRect Bounds, float Scale) {
    public Option<(UnitPoint Edge, SKRect Frame)> Panel { get; init; }
    public Seq<StageRegion> Regions { get; init; }
    public HashMap<Key, SKPoint> Targets { get; init; }
    public bool Moving { get; init; }
    public bool Window { get; init; }
    public Activity Activity { get; init; } = Activity.Active;

    public Option<PhysicalAxis> PanelAxis => Panel.Map(static panel => panel.Edge == UnitPoint.Top || panel.Edge == UnitPoint.Bottom ? PhysicalAxis.Horizontal : PhysicalAxis.Vertical);

    public Option<SKRect> Detached(Option<Key> region) => region.Bind(key => Regions.Find(held => held.Key == key)).Bind(static held => held.Window);
}

public closed record ToneField {
    public sealed record Uniform(float Darkest, float Lightest) : ToneField;

    public sealed record Grid(
        SKRect Bounds,
        int Columns,
        int Rows,
        ReadOnlyMemory<(float Darkest, float Lightest)> Cells,
        Option<(float Darkest, float Lightest)> Outside = default) : ToneField {

        public Seq<(T Id, UnitPoint At)> Crossings<T>(Seq<(T Id, float Level, UnitPoint Near)> targets, UnitRect area,
            Func<(float Darkest, float Lightest), Option<float>> sample) where T : notnull
            => targets.IsEmpty || Columns <= 0 || Rows <= 0 || (long)Columns * Rows != Cells.Length ? []
                : FindCrossings(targets, area, [.. Enumerable.Range(0, Cells.Length).Select(at => sample(Cells.Span[at]).IfNone(float.NaN))]);

        private Seq<(T Id, UnitPoint At)> FindCrossings<T>(Seq<(T Id, float Level, UnitPoint Near)> targets, UnitRect area, float[] tones) where T : notnull {
            Vector2 low = area.Low.Vector;
            Vector2 high = area.High.Vector;
            int firstColumn = int.Clamp(int.CreateSaturating(float.Floor(low.X * Columns - 0.5f)), 0, Columns - 1);
            int lastColumn = int.Clamp(int.CreateSaturating(float.Ceiling(high.X * Columns - 0.5f)), firstColumn, Columns - 1);
            int firstRow = int.Clamp(int.CreateSaturating(float.Floor(low.Y * Rows - 0.5f)), 0, Rows - 1);
            int lastRow = int.Clamp(int.CreateSaturating(float.Ceiling(high.Y * Rows - 0.5f)), firstRow, Rows - 1);
            IEnumerable<int> rows = Enumerable.Range(firstRow, lastRow - firstRow + 1);
            IEnumerable<int> columns = Enumerable.Range(firstColumn, lastColumn - firstColumn + 1);
            IEnumerable<int> vertical = Enumerable.Range(firstRow, lastRow - firstRow);
            IEnumerable<int> horizontal = Enumerable.Range(firstColumn, lastColumn - firstColumn);
            return targets.Filter(static target => float.IsFinite(target.Level)).Choose(target => {
                Vector2 preferred = target.Near.Vector;
                IEnumerable<Vector2> points = Edges(1, rows, horizontal, target.Level).Concat(Edges(Columns, vertical, columns, target.Level));
                (Vector2 point, float distance) = points.Select(at => (At: at, Distance: Vector2.DistanceSquared(at, preferred)))
                    .DefaultIfEmpty((At: default, Distance: float.PositiveInfinity)).MinBy(static hit => hit.Distance);
                return float.IsFinite(distance) ? Some((target.Id, UnitPoint.Clamped(point))) : None;
            }).Strict();

            IEnumerable<Vector2> Edges(int stride, IEnumerable<int> down, IEnumerable<int> across, float level)
                => from row in down
                   from column in across
                   let at = row * Columns + column
                   let first = tones[at]
                   let second = tones[at + stride]
                   where float.IsFinite(first) && float.IsFinite(second) && float.Min(first, second) <= level && float.Max(first, second) > level
                   let place = Vector2.Lerp(Center(at), Center(at + stride), (level - first) / (second - first))
                   where place.X >= low.X && place.X <= high.X && place.Y >= low.Y && place.Y <= high.Y
                   select place;

            Vector2 Center(int at) => new((at % Columns + 0.5f) / Columns, (at / Columns + 0.5f) / Rows);
        }

        internal Option<(float Darkest, float Lightest)> Sampled(SKRect frame) {
            SKRect overlap = SKRect.Intersect(Bounds, frame);
            return overlap is { Width: > 0f, Height: > 0f }
                ? Extrema(overlap, Bounds.Contains(frame) ? None : Outside)
                : Outside;
        }

        private Option<(float Darkest, float Lightest)> Extrema(SKRect overlap, Option<(float Darkest, float Lightest)> outside) {
            int left = int.Clamp((int)double.Floor(((double)overlap.Left - Bounds.Left) * Columns / Bounds.Width), 0, Columns);
            int right = int.Clamp((int)double.Ceiling(((double)overlap.Right - Bounds.Left) * Columns / Bounds.Width), left, Columns);
            int top = int.Clamp((int)double.Floor(((double)overlap.Top - Bounds.Top) * Rows / Bounds.Height), 0, Rows);
            int bottom = int.Clamp((int)double.Ceiling(((double)overlap.Bottom - Bounds.Top) * Rows / Bounds.Height), top, Rows);
            (float darkest, float lightest) = (from row in Enumerable.Range(top, bottom - top)
                                               from column in Enumerable.Range(left, right - left)
                                               select Cells.Span[row * Columns + column])
                .Aggregate(outside.IfNone((Darkest: float.PositiveInfinity, Lightest: float.NegativeInfinity)), static (range, cell) =>
                    (Darkest: float.Min(range.Darkest, cell.Darkest), Lightest: float.Max(range.Lightest, cell.Lightest)));
            return darkest <= lightest ? Some((darkest, lightest)) : None;
        }
    }

    public Option<(float Darkest, float Lightest)> Over(SKRect frame)
        => frame is { Width: > 0f, Height: > 0f } ? (this switch {
            Uniform uniform => Some((uniform.Darkest, uniform.Lightest)),
            Grid { Rows: > 0, Columns: > 0, Bounds.Width: > 0f, Bounds.Height: > 0f } grid when (long)grid.Rows * grid.Columns == grid.Cells.Length => grid.Sampled(frame),
            Grid => Option<(float Darkest, float Lightest)>.None,
        }).Filter(static range => range.Darkest >= 0f && range.Darkest <= range.Lightest && range.Lightest <= 1f) : None;
}

public sealed record StageRegion(Key Key, SKRect Frame) {
    public Seq<SKRect> Occupied { get; init; }
    public Option<ToneField> Beneath { get; init; }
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
    internal Sizing Height { get; init; } = Sizing.Content;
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
    internal static (Seq<PaneFrame> Frames, HashMap<Key, PresentationReason> Unfit) Of(Stage stage, SolvedTheme theme, CultureInfo culture, Seq<PaneAsk> asks) {
        float margin = theme.Points(Gap.Float);
        float near = Side.Near.Share(stage, culture);
        SKRect inner = SKRect.Inflate(stage.Bounds, -margin, -margin);
        (float strip, HashMap<Key, PaneFrame> anchored) = asks.Filter(static ask => ask.Place is Place.Panel or Place.Beside { Source.IsNone: true }).Fold(
            (Strip: 0f, Laid: HashMap<Key, PaneFrame>()),
            (held, ask) => stage.Panel.Filter(_ => ask.Place is Place.Panel)
                .Map(panel => Fits(ask, theme, panel.Frame.Size)
                    ? held with { Laid = held.Laid.Add(ask.Pane, new PaneFrame(ask.Pane, panel.Frame, PanePlane.Docked, Side.Near)) }
                    : held)
                .IfNone(() => Sized(ask, theme, inner.Width - held.Strip, inner.Height)
                    .Map(size => SKRect.Create(new SKPoint(float.Lerp(inner.Left + held.Strip, inner.Right - held.Strip - size.Width, near), inner.Top), size))
                    .Map(frame => (Strip: held.Strip + frame.Width + margin, Laid: held.Laid.Add(ask.Pane, new PaneFrame(ask.Pane, frame, PanePlane.Above, Side.Near))))
                    .IfNone(held)));
        SKRect room = new(inner.Left + strip * (1f - near), inner.Top, inner.Right - strip * near, inner.Bottom);
        Seq<(Option<Key> Region, SKRect Room, Seq<SKRect> Occupied)> whole = [(None, room, stage.Regions
            .Filter(static region => region.Window.IsNone).Bind(static region => region.Occupied))];
        Seq<(Option<Key> Region, SKRect Room, Seq<SKRect> Occupied)> each = stage.Regions
            .Map(region => (Region: Some(region.Key), Room: SKRect.Intersect(SKRect.Inflate(region.Frame, -margin, -margin),
                region.Window.Map(window => SKRect.Inflate(window, -margin, -margin)).IfNone(room)),
                region.Occupied)).Strict();
        HashMap<Key, Seq<PaneFrame>> floated = asks
            .Bind(ask => ask.Place switch {
                Place.Floating floating => floating.Region.Map(stage: whole, active: each.Head.Map(static first => Seq(first)).IfNone(whole), each: each)
                    .Map(target => (Ask: ask, Floating: floating, Target: target)),
                Place.Panel or Place.Beside or Place.Pointer or Place.Modal => [],
            })
            .Fold(
                (Taken: HashMap<Option<Key>, Seq<SKRect>>(), Laid: HashMap<Key, Seq<PaneFrame>>()),
                (state, row) => (
                    from size in Sized(row.Ask, theme, row.Target.Room.Width, row.Target.Room.Height)
                    let at = row.Ask.Moved.Filter(_ => row.Floating.Movable).IfNone(row.Floating.At)
                    let window = row.Target.Region.Filter(region => stage.Detached(Some(region)).IsSome)
                    let taken = state.Taken.Find(window).IfNone([])
                    from frame in Cleared(row.Target.Room, row.Floating.Overlaps ? [] : row.Target.Occupied + taken, size, at, margin)
                    let pane = new PaneFrame(row.Ask.Pane, frame, PanePlane.Above, Nearest(frame, stage.Detached(row.Target.Region).IfNone(stage.Bounds), stage, culture)) {
                        Region = row.Target.Region,
                        Room = row.Target.Room,
                    }
                    select (Taken: row.Floating.Overlaps ? state.Taken : state.Taken.AddOrUpdate(window, taken.Add(frame)),
                        Laid: state.Laid.AddOrUpdate(row.Ask.Pane, frames => frames.Add(pane), Seq(pane))))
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
        return (laid.Bind(static held => held.Laid.ToSeq().Flatten()), toHashMap(laid.Filter(static held =>
            held.Laid.IsNone).Map(static held => (held.Pane, PresentationReason.Unfit))));
    }

    private static Option<SKRect> Cleared(SKRect room, Seq<SKRect> occupied, SKSize size, UnitPoint at, float margin) {
        SKPoint anchor = new(float.Lerp(room.Left, room.Right - size.Width, (float)at.X), float.Lerp(room.Top, room.Bottom - size.Height, (float)at.Y));
        return Some(SKRect.Create(anchor, size)).Filter(Free)
            || toSeq(Edges(PhysicalAxis.Horizontal).Cartesian(Edges(PhysicalAxis.Vertical), (x, y) => SKRect.Create(new SKPoint(x, y), size))
                .Where(Free).MinItemsBy(frame => SKPoint.DistanceSquared(anchor, frame.Location))).Head;

        bool Free(SKRect frame) => !occupied.Exists(frame.IntersectsWith);

        Seq<float> Edges(PhysicalAxis axis)
            => axis.Of(anchor).Cons(occupied.Bind(box => Seq(axis.Of(box.Location) - margin - axis.Of(size), axis.End(box) + margin)))
                .Filter(start => start >= axis.Of(room.Location) && start <= axis.End(room) - axis.Of(size)).Distinct().Strict();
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
        float gap = (ask.Place is Place.Pointer pointer ? pointer.Offset : None).Map(theme.Points).IfNone(() => theme.Points(ask.Gap));
        return Sized(ask, theme, area.Width, area.Height)
            .Map(size => SKRect.Create(new SKPoint(
                Start(PhysicalAxis.Horizontal, ask, source, size, area, gap, culture.TextInfo.IsRightToLeft ? 1f : 0f),
                Start(PhysicalAxis.Vertical, ask, source, size, area, gap, 0f)), size))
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

    private static bool Fits(PaneAsk ask, SolvedTheme theme, SKSize room)
        => room is { Width: > 0f, Height: > 0f }
            && room.Width >= ask.Width.Limits.Solved(theme).Least
            && room.Height >= ask.Height.Limits.Solved(theme).Least;

    private static Option<SKSize> Sized(PaneAsk ask, SolvedTheme theme, float room, float tall) {
        float Extent(Sizing sizing, float space, float content) => float.Min(space, sizing.Based(sizing.Stretches ? space : content, space, theme));
        bool NeedsContent(Sizing sizing) => sizing is not (Sizing.Fixed or Sizing.Share) && !sizing.Stretches;

        return from available in Some(new SKSize(room, tall)).Filter(size => Fits(ask, theme, size))
               let natural = NeedsContent(ask.Width) ? Some(ask.Fitted(available.Width)) : None
               let width = Extent(ask.Width, available.Width, natural.Map(static fit => fit.Width).IfNone(0f))
               let height = Extent(ask.Height, available.Height, NeedsContent(ask.Height)
                   ? natural.Filter(_ => width == available.Width).IfNone(() => ask.Fitted(width)).Height : 0f)
               where width > 0f && height > 0f
               select new SKSize(width, height);
    }

    private static Side Nearest(SKRect frame, SKRect bounds, Stage stage, CultureInfo culture)
        => toSeq(Side.Items).Map(side => (Side: side, Distance: MathF.Abs(side.Axis.Of(bounds.Location) + side.Share(stage,
            culture) * side.Axis.Of(bounds.Size) - side.Axis.Of(new SKPoint(frame.MidX, frame.MidY)))))
            .MinBy(static held => held.Distance).Side;
}
