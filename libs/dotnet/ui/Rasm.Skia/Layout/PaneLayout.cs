using System.Collections.Generic;
using System.Globalization;
using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Hosting;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Layout;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Stage(SKRect Bounds, float Scale) {
    public Option<(UnitPoint Edge, SKRect Frame)> Panel { get; init; }
    public Seq<StageRegion> Regions { get; init; }
    public Option<Key> ActiveRegion { get; init; }
    public HashMap<Key, SKPoint> Targets { get; init; }
    public bool Moving { get; init; }
    public bool Holding { get; init; }
    public bool Window { get; init; }
    public Activity Activity { get; init; } = Activity.Active;

    public Option<PhysicalAxis> PanelAxis => Panel.Map(static panel => panel.Edge == UnitPoint.Top || panel.Edge == UnitPoint.Bottom ? PhysicalAxis.Horizontal : PhysicalAxis.Vertical);

    public Option<StageRegion> Active => ActiveRegion.Bind(key => Regions.Find(held => held.Key == key)) || Regions.Head;

    public Option<SKRect> Detached(Option<Key> region) => region.Bind(key => Regions.Find(held => held.Key == key)).Bind(static held => held.Window);

    public static Option<(UnitPoint Edge, SKRect Frame)> Edged(SKRect covered, SKRect panel)
        => panel.IsEmpty || covered.IsEmpty ? None : Some(Seq(
                (Edge: UnitPoint.Trailing, Exposed: (panel.Right - covered.Right) / panel.Width),
                (Edge: UnitPoint.Leading, Exposed: (covered.Left - panel.Left) / panel.Width),
                (Edge: UnitPoint.Bottom, Exposed: (panel.Bottom - covered.Bottom) / panel.Height),
                (Edge: UnitPoint.Top, Exposed: (covered.Top - panel.Top) / panel.Height))
            .MaxBy(static side => float.Min(side.Exposed, 1f)))
            .Filter(static side => side.Exposed > 0f)
            .Map(side => (side.Edge, SKRect.Create(panel.Left - covered.Left, panel.Top - covered.Top, panel.Width, panel.Height)));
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
            Func<(float Darkest, float Lightest), Option<float>> sample) where T : notnull {
            return targets.IsEmpty || Columns <= 0 || Rows <= 0 || (long)Columns * Rows != Cells.Length ? [] : Find();

            Seq<(T Id, UnitPoint At)> Find() {
                Vector2 low = Vector2.Min(area.Low.Vector, area.High.Vector);
                Vector2 high = Vector2.Max(area.Low.Vector, area.High.Vector);
                int firstColumn = int.Clamp(int.CreateSaturating(float.Floor(low.X * Columns - 0.5f)), 0, Columns - 1);
                int lastColumn = int.Clamp(int.CreateSaturating(float.Ceiling(high.X * Columns - 0.5f)), firstColumn, Columns - 1);
                int firstRow = int.Clamp(int.CreateSaturating(float.Floor(low.Y * Rows - 0.5f)), 0, Rows - 1);
                int lastRow = int.Clamp(int.CreateSaturating(float.Ceiling(high.Y * Rows - 0.5f)), firstRow, Rows - 1);
                int width = lastColumn - firstColumn + 1;
                int height = lastRow - firstRow + 1;
                float[] tones = [.. from row in Enumerable.Range(firstRow, height)
                                    from column in Enumerable.Range(firstColumn, width)
                                    select sample(Cells.Span[row * Columns + column]).Filter(float.IsFinite).IfNone(float.NaN)];
                return targets.Choose(target => {
                    Vector2 preferred = target.Near.Vector;
                    (Vector2 point, float distance) = Edges(1, height, width - 1, target.Level)
                        .Concat(Edges(width, height - 1, width, target.Level))
                        .Select(at => (At: at, Distance: Vector2.DistanceSquared(at, preferred)))
                        .DefaultIfEmpty((At: default, Distance: float.PositiveInfinity)).MinBy(static hit => hit.Distance);
                    return float.IsFinite(distance) ? Some((target.Id, UnitPoint.Clamped(point))) : None;
                }).Strict();

                IEnumerable<Vector2> Edges(int stride, int rowCount, int columnCount, float level)
                    => from row in Enumerable.Range(0, rowCount)
                       from column in Enumerable.Range(0, columnCount)
                       let at = row * width + column
                       let first = tones[at]
                       let second = tones[at + stride]
                       where first != second && float.Min(first, second) <= level && level <= float.Max(first, second)
                       let place = Vector2.Lerp(Center(at), Center(at + stride), (float)(((double)level - first) / ((double)second - first)))
                       where place.X >= low.X && place.X <= high.X && place.Y >= low.Y && place.Y <= high.Y
                       select place;

                Vector2 Center(int at) => new((firstColumn + at % width + 0.5f) / Columns, (firstRow + at / width + 0.5f) / Rows);
            }
        }

        internal Option<(float Darkest, float Lightest)> Sampled(SKRect frame) {
            SKRect overlap = SKRect.Intersect(Bounds, frame);
            return overlap is { Width: > 0f, Height: > 0f } ? Range() : Outside;

            Option<(float Darkest, float Lightest)> Range() {
                int left = int.Clamp(int.CreateSaturating(double.Floor(((double)overlap.Left - Bounds.Left) * Columns / Bounds.Width)), 0, Columns);
                int right = int.Clamp(int.CreateSaturating(double.Ceiling(((double)overlap.Right - Bounds.Left) * Columns / Bounds.Width)), left, Columns);
                int top = int.Clamp(int.CreateSaturating(double.Floor(((double)overlap.Top - Bounds.Top) * Rows / Bounds.Height)), 0, Rows);
                int bottom = int.Clamp(int.CreateSaturating(double.Ceiling(((double)overlap.Bottom - Bounds.Top) * Rows / Bounds.Height)), top, Rows);
                (float darkest, float lightest) = (from row in Enumerable.Range(top, bottom - top)
                                                   from column in Enumerable.Range(left, right - left)
                                                   select Cells.Span[row * Columns + column])
                    .Aggregate(Outside.Filter(_ => !Bounds.Contains(frame)).IfNone((Darkest: float.PositiveInfinity, Lightest: float.NegativeInfinity)), static (range, cell) =>
                        (Darkest: float.Min(range.Darkest, cell.Darkest), Lightest: float.Max(range.Lightest, cell.Lightest)));
                return darkest <= lightest ? Some((darkest, lightest)) : None;
            }
        }
    }

    public Option<(float Darkest, float Lightest)> Over(SKRect frame)
        => frame is { Width: > 0f, Height: > 0f } && SpatialIndex.Finite(frame) ? (this switch {
            Uniform uniform => Some((uniform.Darkest, uniform.Lightest)),
            Grid { Rows: > 0, Columns: > 0, Bounds: { Width: > 0f, Height: > 0f } } grid
                when SpatialIndex.Finite(grid.Bounds) && (long)grid.Rows * grid.Columns == grid.Cells.Length => grid.Sampled(frame),
            Grid => Option<(float Darkest, float Lightest)>.None,
        }).Filter(static range => range.Darkest >= 0f && range.Darkest <= range.Lightest && range.Lightest <= 1f) : None;
}

public sealed record StageRegion(Key Key, SKRect Frame) {
    public Seq<SKRect> Occupied { get; init; }
    public Seq<SKRect> Subjects { get; init; }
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
    internal StyleLength Gap { get; init; } = Styling.Gap.Row;
    internal Option<UnitPoint> Moved { get; init; }
    internal Seq<(Option<Key> Region, UnitPoint At)> Kept { get; init; }
}

internal sealed record PaneFrame(Key Pane, SKRect Frame, PanePlane Plane, Side Nearest) {
    internal Option<Key> Region { get; init; }
    internal Option<UnitPoint> At { get; init; }
    internal SKRect Room { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PaneLayout {
    internal static (Seq<PaneFrame> Frames, HashMap<Key, SkiaReason> Unfit) Of(Stage stage, SolvedTheme theme, CultureInfo culture, Seq<PaneAsk> asks) {
        float margin = theme.Points(Gap.Float);
        float near = Side.Near.Share(stage, culture);
        SKRect inner = Inset(stage.Bounds, margin);
        (float strip, HashMap<Key, PaneFrame> anchored) = asks.Filter(static ask => ask.Place is Place.Panel or Place.Beside { Source.IsNone: true }).Fold(
            (Strip: 0f, Laid: HashMap<Key, PaneFrame>()),
            (held, ask) => stage.Panel.Filter(_ => ask.Place is Place.Panel)
                .Map(panel => Fits(ask, theme, panel.Frame.Size)
                    ? held with { Laid = held.Laid.Add(ask.Pane, new PaneFrame(ask.Pane, panel.Frame, PanePlane.Docked, Side.Near)) }
                    : held)
                .IfNone(() => Sized(ask, theme, new SKSize(inner.Width - held.Strip, inner.Height))
                    .Map(size => SKRect.Create(new SKPoint(float.Lerp(inner.Left + held.Strip, inner.Right - held.Strip - size.Width, near), inner.Top), size))
                    .Map(frame => (Strip: held.Strip + frame.Width + margin, Laid: held.Laid.Add(ask.Pane, new PaneFrame(ask.Pane, frame, PanePlane.Above, Side.Near))))
                    .IfNone(held)));
        SKRect room = SKRect.Create(inner.Left + strip * (1f - near), inner.Top, float.Max(0f, inner.Width - strip), inner.Height);
        Seq<StageRegion> attached = stage.Regions.Filter(static region => region.Window.IsNone).Strict();
        Seq<(Option<Key> Region, SKRect Room, Seq<SKRect> Occupied, Seq<SKRect> Subjects)> whole = [
            (None, room, attached.Bind(static region => region.Occupied).Strict(), attached.Bind(static region => region.Subjects).Strict())];
        Seq<(Option<Key> Region, SKRect Room, Seq<SKRect> Occupied, Seq<SKRect> Subjects)> each = stage.Regions
            .Map(region => (Region: Some(region.Key), Room: SKRect.Intersect(Inset(region.Frame, margin),
                region.Window.Map(window => Inset(window, margin)).IfNone(room)),
                region.Occupied, region.Subjects)).Strict();
        Option<(Option<Key> Region, SKRect Room, Seq<SKRect> Occupied, Seq<SKRect> Subjects)> active =
            stage.Active.Bind(found => each.Find(target => target.Region == Some(found.Key)));
        HashMap<Key, Seq<PaneFrame>> floated = asks
            .Bind(ask => ask.Place switch {
                Place.Floating floating => floating.Region.Map(stage: whole, active: active.Map(static first => Seq(first)).IfNone(whole), each: each)
                    .Map(target => (Ask: ask, Floating: floating, Target: target)),
                Place.Panel or Place.Beside or Place.Pointer or Place.Modal => [],
            })
            .Fold(
                (Taken: HashMap<Option<Key>, Seq<SKRect>>(), Laid: HashMap<Key, Seq<PaneFrame>>()),
                (state, row) => (
                    from size in Sized(row.Ask, theme, row.Target.Room.Size)
                    let window = row.Target.Region.Filter(region => stage.Detached(Some(region)).IsSome)
                    let taken = state.Taken.Find(window).IfNone([])
                    let occupied = row.Floating.Overlaps ? Seq<SKRect>() : row.Target.Occupied + taken
                    from at in row.Ask.Moved.Filter(_ => row.Floating.Movable)
                        || row.Ask.Kept.Find(held => held.Region == row.Target.Region && row.Floating.At.Exists(held.At.Equals)).Map(static held => held.At)
                        || Chosen(row.Floating.At, row.Target.Room, size, occupied, row.Target.Subjects)
                    from frame in Cleared(row.Target.Room, occupied, size, at, margin)
                    let pane = new PaneFrame(row.Ask.Pane, frame, PanePlane.Above, Nearest(frame, stage.Detached(row.Target.Region).IfNone(stage.Bounds), stage, culture)) {
                        Region = row.Target.Region,
                        At = at,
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
            Place.Modal => Sized(ask, theme, inner.Size)
                .Map(size => SKRect.Create(stage.Bounds.MidX - size.Width / 2f, stage.Bounds.MidY - size.Height / 2f, size.Width, size.Height))
                .Map(frame => Seq(new PaneFrame(ask.Pane, frame, PanePlane.Above, Nearest(frame, stage.Bounds, stage, culture)))),
        })).Strict();
        return (laid.Bind(static held => held.Laid.ToSeq().Flatten()), toHashMap(laid.Filter(static held =>
            held.Laid.IsNone).Map(static held => (held.Pane, SkiaReason.Unfit))));
    }

    private static SKRect Inset(SKRect rect, float margin) {
        SKRect standard = rect.Standardized;
        float pad = float.IsFinite(margin) ? float.Max(0f, margin) : 0f;
        return SKRect.Inflate(standard, -float.Min(pad, standard.Width / 2f), -float.Min(pad, standard.Height / 2f));
    }

    private static SKRect Travel(SKRect room, SKSize size)
        => new(room.Left, room.Top, float.Max(room.Left, Before(room.Right, size.Width)), float.Max(room.Top, Before(room.Bottom, size.Height)));

    private static SKRect Rested(SKRect travel, SKSize size, UnitPoint at)
        => SKRect.Create(new SKPoint(float.Lerp(travel.Left, travel.Right, (float)at.X), float.Lerp(travel.Top, travel.Bottom, (float)at.Y)), size);

    private static float Before(float edge, float extent) {
        float start = edge - extent;
        return start + extent > edge ? float.BitDecrement(start) : start;
    }

    private static Option<UnitPoint> Chosen(Seq<UnitPoint> places, SKRect room, SKSize size, Seq<SKRect> occupied, Seq<SKRect> subjects) {
        SKRect travel = Travel(room, size);
        return places.Find(at => Clear(at, occupied + subjects)) || places.Find(at => Clear(at, occupied)) || places.Head;

        bool Clear(UnitPoint at, Seq<SKRect> boxes) => Rested(travel, size, at) is var frame && !boxes.Exists(box => frame.IntersectsWith(box.Standardized));
    }

    private static Option<SKRect> Cleared(SKRect room, Seq<SKRect> occupied, SKSize size, UnitPoint at, float margin) {
        SKRect travel = Travel(room, size);
        SKRect preferred = Rested(travel, size, at);
        SKPoint anchor = preferred.Location;
        SKRect reach = SKRect.Inflate(room, margin, margin);
        Seq<SKRect> nearby = occupied.Map(static box => box.Standardized)
            .Filter(box => SpatialIndex.Finite(box) && box is { Width: > 0f, Height: > 0f } && box.IntersectsWithInclusive(reach)).Strict();
        return nearby.Exists(preferred.IntersectsWith) ? (margin > 0f ? Shifted(margin) : None) || Shifted(0f) : Some(preferred);

        Option<SKRect> Shifted(float gap) {
            Seq<SKRect> obstacles = nearby.Map(box => SKRect.Inflate(box, gap, gap)).Strict();
            SpatialIndex<SKRect> index = SpatialIndex.Of(obstacles.Map(static box => (box, box)));
            SKRect chosen = Edges(PhysicalAxis.Horizontal).Cartesian(Edges(PhysicalAxis.Vertical), (x, y) => SKRect.Create(x, y, size.Width, size.Height))
                .Where(frame => !index.Overlaps(frame)).DefaultIfEmpty().MinBy(frame => double.Hypot((double)frame.Left - anchor.X, (double)frame.Top - anchor.Y));
            return chosen.IsEmpty ? None : Some(chosen);

            Seq<float> Edges(PhysicalAxis axis) {
                float low = axis.Of(travel.Location);
                float high = axis.End(travel);
                return toSeq((Seq(axis.Of(anchor), low, high) + obstacles.Bind(box => Seq(Before(axis.Of(box.Location), axis.Of(size)), axis.End(box))))
                    .Map(start => float.Clamp(start, low, high)).Distinct()).Strict();
            }
        }
    }

    private static Option<PaneFrame> Beside(Stage stage, SolvedTheme theme, CultureInfo culture, PaneAsk ask) {
        float margin = theme.Points(Gap.Float);
        Option<SKRect> detached = stage.Detached(ask.Region);
        SKRect bounds = detached.IfNone(stage.Bounds);
        SKRect source = ask.Source.IfNone(SKRect.Create(bounds.MidX, bounds.MidY, 0f, 0f));
        Option<SKRect> docked = stage.Panel.Map(static panel => panel.Frame).Filter(frame => detached.IsNone && frame.Contains(source));
        SKRect area = Inset(docked.Map(frame => SKRect.Union(bounds, frame)).IfNone(bounds), margin);
        Option<Key> target = ask.Place switch {
            Place.Beside { Source: var key } => key.Filter(stage.Targets.ContainsKey),
            Place.Panel or Place.Floating or Place.Pointer or Place.Modal => None,
        };
        float gap = (ask.Place is Place.Pointer pointer ? pointer.Offset : None).Map(theme.Points).IfNone(() => theme.Points(ask.Gap));
        return Sized(ask, theme, area.Size)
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
        float before = low - gap - extent;
        float after = high + gap;
        return axis.Of(ask.Side) switch {
            0f => Outside(before, after),
            1f => Outside(after, before),
            var share => float.Clamp(float.Lerp(low, high - extent, share is 0.5f ? align : share), least, most),
        };

        float Outside(float preferred, float opposite) => float.Clamp(
            ask.Flips && (preferred < least || preferred > most) && opposite >= least && opposite <= most ? opposite : preferred, least, most);
    }

    private static bool Fits(PaneAsk ask, SolvedTheme theme, SKSize room)
        => room is { Width: > 0f, Height: > 0f }
            && room.Width >= ask.Width.Limits.Solved(theme).Least
            && room.Height >= ask.Height.Limits.Solved(theme).Least;

    private static Option<SKSize> Sized(PaneAsk ask, SolvedTheme theme, SKSize room) {
        float Extent(Sizing sizing, float space, float content) => float.Min(space, sizing.Based(sizing.Stretches ? space : content, space, theme));
        return Fits(ask, theme, room) ? Fit() : None;

        Option<SKSize> Fit() {
            Option<SKSize> natural = ask.Width is Sizing.Fit ? Some(ask.Fitted(room.Width)) : None;
            float width = Extent(ask.Width, room.Width, natural.Map(static fit => fit.Width).IfNone(0f));
            float height = Extent(ask.Height, room.Height, ask.Height is Sizing.Fit
                ? natural.Filter(_ => width.CompareTo(room.Width) is 0).IfNone(() => ask.Fitted(width)).Height : 0f);
            return width > 0f && height > 0f ? Some(new SKSize(width, height)) : None;
        }
    }

    private static Side Nearest(SKRect frame, SKRect bounds, Stage stage, CultureInfo culture)
        => toSeq(Side.Items).Map(side => (Side: side, Distance: MathF.Abs(side.Axis.Of(bounds.Location) + side.Share(stage,
            culture) * side.Axis.Of(bounds.Size) - side.Axis.Of(new SKPoint(frame.MidX, frame.MidY)))))
            .MinBy(static held => held.Distance).Side;
}
