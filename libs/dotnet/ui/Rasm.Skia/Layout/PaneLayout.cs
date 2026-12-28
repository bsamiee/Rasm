using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Hosting;
using Rasm.Skia.Panels;
using Rasm.Skia.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Layout;

// --- [TYPES] ---------------------------------------------------------------------------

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
