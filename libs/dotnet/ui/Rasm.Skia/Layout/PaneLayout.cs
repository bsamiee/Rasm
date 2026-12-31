using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using Rasm.Skia.Hosting;
using Rasm.Skia.Panels;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Layout;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record PaneAsk(PaneContent Content, Func<float, SKSize> Fitted) {
    internal Option<SKRect> Source { get; init; }
    internal Option<Key> Region { get; init; }
    internal UnitPoint Side { get; init; } = UnitPoint.Bottom;
    internal bool Flips { get; init; } = true;
    internal StyleLength Gap { get; init; } = Styling.Gap.Row;
    internal Option<UnitPoint> Moved { get; init; }
    internal Option<SKPoint> Dragged { get; init; }
    internal Seq<(Option<Key> Region, UnitPoint At)> Kept { get; init; }
}

internal sealed record PaneFrame(Key Pane, SKRect Frame, PanePlane Plane) {
    internal Option<Key> Region { get; init; }
    internal Option<UnitPoint> At { get; init; }
    internal SKRect Room { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PaneLayout {
    private sealed record Area(Option<Key> Region, SKRect Room, Seq<SKRect> Occupied, Seq<SKRect> Subjects);

    internal static (Seq<PaneFrame> Frames, HashMap<Key, SkiaReason> Unfit) Of(Stage stage, SolvedTheme theme, CultureInfo culture, Seq<PaneAsk> asks) {
        float margin = theme.Points(Gap.Float);
        float near = stage.DockEdge.Map(static edge => (float)edge.X).Filter(static at => at is 0f or 1f).IfNone(culture.TextInfo.IsRightToLeft ? 0f : 1f);
        SKRect inner = Inset(stage.Bounds, margin);
        (float strip, HashMap<Key, PaneFrame> anchored) = asks.Filter(static ask => ask.Content.Place is Place.Panel or Place.Beside { Source.IsNone: true }).Fold(
            (Strip: 0f, Laid: HashMap<Key, PaneFrame>()),
            (held, ask) => stage.Panel.Filter(_ => ask.Content.Place is Place.Panel)
                .Map(panel => Fits(ask, theme, panel.Frame.Size)
                    ? held with { Laid = held.Laid.Add(ask.Content.Pane, new PaneFrame(ask.Content.Pane, panel.Frame, PanePlane.Docked)) }
                    : held)
                .IfNone(() => Sized(ask, theme, new SKSize(inner.Width - held.Strip, inner.Height))
                    .Map(size => SKRect.Create(new SKPoint(float.Lerp(inner.Left + held.Strip, inner.Right - held.Strip - size.Width, near), inner.Top), size))
                    .Map(frame => (Strip: held.Strip + frame.Width + margin, Laid: held.Laid.Add(ask.Content.Pane, new PaneFrame(ask.Content.Pane, frame, PanePlane.Above))))
                    .IfNone(held)));
        SKRect room = SKRect.Create(inner.Left + strip * (1f - near), inner.Top, float.Max(0f, inner.Width - strip), inner.Height);
        Seq<StageRegion> attached = stage.Regions.Filter(static region => region.Window.IsNone).Strict();
        Seq<Area> whole = [new(None, room, attached.Bind(static region => region.Occupied).Strict(), attached.Bind(static region => region.Subjects).Strict())];
        Seq<Area> each = stage.Regions.Map(region => new Area(region.Key, SKRect.Intersect(Inset(region.Available.IfNone(region.Frame), margin),
            region.Window.Map(window => Inset(window, margin)).IfNone(room)), region.Occupied, region.Subjects)).Strict();
        Option<Area> active = stage.Active.Bind(found => each.Find(target => target.Region == Some(found.Key)));
        HashMap<Key, Seq<PaneFrame>> floated = asks
            .Bind(ask => ask.Content.Place switch {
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
                    let separate = row.Floating.Window
                    from frame in separate.Map(offset => SKRect.Create(row.Ask.Dragged.IfNone(() => row.Target.Room.Location + new SKPoint(offset.X, offset.Y)), size))
                        || Cleared(row.Target.Room, occupied, size, at, margin, row.Ask.Dragged.IsSome || row.Floating.Overlaps ? [] : row.Target.Subjects)
                    let pane = new PaneFrame(row.Ask.Content.Pane, frame, separate.IsSome ? PanePlane.Window : PanePlane.Above) {
                        Region = row.Target.Region,
                        At = at,
                        Room = row.Target.Room,
                    }
                    select (Taken: row.Floating.Overlaps || separate.IsSome ? state.Taken : state.Taken.AddOrUpdate(window, taken.Add(frame)),
                        Laid: state.Laid.AddOrUpdate(row.Ask.Content.Pane, frames => frames.Add(pane), Seq(pane))))
                    .IfNone(state)).Laid;
        Seq<(Key Pane, Seq<PaneFrame> Laid)> laid = asks.Map(ask => (ask.Content.Pane, ask.Content.Place switch {
            Place.Panel or Place.Beside { Source.IsNone: true } => anchored.Find(ask.Content.Pane).ToSeq(),
            Place.Beside => Beside(stage, theme, culture, ask).ToSeq(),
            Place.Floating => floated.Find(ask.Content.Pane).IfNone([]),
            Place.Pointer => Beside(stage, theme, culture, ask with { Side = new(Fraction.MaxValue, Fraction.MaxValue), Flips = true }).ToSeq(),
            Place.Modal => Sized(ask, theme, inner.Size).Map(size => new PaneFrame(ask.Content.Pane, SKRect.Create(
                stage.Bounds.MidX - size.Width / 2f, stage.Bounds.MidY - size.Height / 2f, size.Width, size.Height), PanePlane.Above)).ToSeq(),
        })).Strict();
        return (laid.Bind(static held => held.Laid), toHashMap(laid.Filter(static held => held.Laid.IsEmpty).Map(static held => (held.Pane, SkiaReason.Unfit))));
    }

    private static SKRect Inset(SKRect rect, float margin) {
        SKRect standard = rect.Standardized;
        float pad = float.IsFinite(margin) ? float.Max(0f, margin) : 0f;
        return SKRect.Inflate(standard, -float.Min(pad, standard.Width / 2f), -float.Min(pad, standard.Height / 2f));
    }

    private static bool Fits(PaneAsk ask, SolvedTheme theme, SKSize room)
        => room is { Width: > 0f, Height: > 0f }
            && room.Width >= ask.Content.Width.Bounds(theme).Least
            && room.Height >= ask.Content.Height.Bounds(theme).Least;

    private static Option<SKSize> Sized(PaneAsk ask, SolvedTheme theme, SKSize room) {
        float Extent(Sizing sizing, float space, float content) => float.Min(space, sizing.Based(sizing.Stretches ? space : content, space, theme));
        return Fits(ask, theme, room) ? Fit() : None;

        Option<SKSize> Fit() {
            Option<SKSize> natural = ask.Content.Width is Sizing.Fit ? Some(ask.Fitted(room.Width)) : None;
            float width = Extent(ask.Content.Width, room.Width, natural.Map(static fit => fit.Width).IfNone(0f));
            float height = Extent(ask.Content.Height, room.Height, ask.Content.Height is Sizing.Fit
                ? natural.Filter(_ => width.CompareTo(room.Width) is 0).IfNone(() => ask.Fitted(width)).Height : 0f);
            return width > 0f && height > 0f ? Some(new SKSize(width, height)) : None;
        }
    }

    // --- [FLOATING]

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

    private static Option<SKRect> Cleared(SKRect room, Seq<SKRect> occupied, SKSize size, UnitPoint at, float margin, Seq<SKRect> subjects)
        => subjects.IsEmpty ? Free(room, occupied, size, at, margin)
            : Free(room, occupied + subjects, size, at, margin) || Free(room, occupied, size, at, margin);

    private static Option<SKRect> Free(SKRect room, Seq<SKRect> occupied, SKSize size, UnitPoint at, float margin) {
        SKRect travel = Travel(room, size);
        SKRect preferred = Rested(travel, size, at);
        SKPoint anchor = preferred.Location;
        SKRect reach = SKRect.Inflate(room, margin, margin);
        Seq<SKRect> nearby = occupied.Map(static box => box.Standardized)
            .Filter(box => Figure.HasArea(box) && box.IntersectsWithInclusive(reach)).Strict();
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

    // --- [BESIDE]

    private static Option<PaneFrame> Beside(Stage stage, SolvedTheme theme, CultureInfo culture, PaneAsk ask) {
        float margin = theme.Points(Gap.Float);
        Option<SKRect> detached = stage.Detached(ask.Region);
        SKRect bounds = detached.IfNone(stage.Bounds);
        SKRect source = ask.Source.IfNone(SKRect.Create(bounds.MidX, bounds.MidY, 0f, 0f));
        Option<SKRect> docked = stage.Panel.Map(static panel => panel.Frame).Filter(frame => detached.IsNone && frame.Contains(source));
        SKRect area = Inset(docked.Map(frame => SKRect.Union(bounds, frame)).IfNone(bounds), margin);
        Option<Key> target = ask.Content.Place switch {
            Place.Beside { Source: var key } => key.Filter(stage.Targets.ContainsKey),
            Place.Panel or Place.Floating or Place.Pointer or Place.Modal => None,
        };
        float gap = (ask.Content.Place is Place.Pointer pointer ? pointer.Offset : None).Map(theme.Points).IfNone(() => theme.Points(ask.Gap));
        return Sized(ask, theme, area.Size)
            .Map(size => SKRect.Create(new SKPoint(
                Start(PhysicalAxis.Horizontal, ask, source, size, area, gap, culture.TextInfo.IsRightToLeft ? 1f : 0f),
                Start(PhysicalAxis.Vertical, ask, source, size, area, gap, 0f)), size))
            .Map(frame => new PaneFrame(ask.Content.Pane, frame, (target.IsSome, docked.Exists(panel => !panel.Contains(frame))) switch {
                (true, _) => PanePlane.Framed,
                (false, true) => PanePlane.Window,
                (false, false) => PanePlane.Above,
            }) { Region = target || ask.Region });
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
}
