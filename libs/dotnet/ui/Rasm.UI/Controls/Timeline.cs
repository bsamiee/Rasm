using System.Numerics;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Controls;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface ITimelineView { }

public enum IntervalOverlap {
    Closed,
    HalfOpen,
}

// --- [MODELS] --------------------------------------------------------------------------

public closed record Cue {
    public sealed record Clip(AxisRange Span) : Cue;

    public sealed record Point(float At) : Cue {
        public StyleRole Role { get; init; } = StyleRole.Needle;
    }

    internal (float Low, float High) Bounds
        => this switch {
            Clip clip => (clip.Span.Low, clip.Span.High),
            Point point => (point.At, point.At),
        };

    internal bool Overlaps(float low, float high, IntervalOverlap semantics)
        => this switch {
            Clip clip => semantics switch {
                IntervalOverlap.Closed => clip.Span.High >= low && clip.Span.Low <= high,
                IntervalOverlap.HalfOpen => clip.Span.High > low && clip.Span.Low < high,
            },
            Point point => point.At >= low && point.At <= high,
        };

    internal Seq<float> Handles
        => this switch {
            Clip clip => [clip.Span.Mid, clip.Span.From, clip.Span.To],
            Point point => [point.At],
        };

    internal Cue Moved(Seq<(int Handle, float To)> moves)
        => this switch {
            Clip clip => moves.Find(static move => move.Handle is 0).Match(
                    Some: body => clip.Span.Shifted(body.To - clip.Span.Mid),
                    None: () => AxisRange.Validated(
                        moves.Filter(static move => move.Handle is 1).Last.Map(static move => move.To).IfNone(clip.Span.From),
                        moves.Filter(static move => move.Handle is 2).Last.Map(static move => move.To).IfNone(clip.Span.To)).ToOption())
                .Filter(static span => span.From < span.To).Map(static span => (Cue)new Clip(span)).IfNone(clip),
            Point point => moves.Last.Map(move => (Cue)(point with { At = move.To })).IfNone(point),
        };
}

public sealed record Lane<T>(Key Key, string Name, Seq<T> Items) where T : notnull {
    public Seq<Lane<T>> Children { get; init; }
    public bool Locked { get; init; }
    public bool Muted { get; init; }
    public bool Collapsed { get; init; }
}

public sealed record Timeline<T>(PlotPlane.Track Plane, Bound<Seq<Lane<T>>> Lanes, Func<T, Key> Identity, Lens<T, Cue> Timed) : View.Component, ITimelineView where T : notnull {

    // --- [STATE]

    private static readonly Key s_timelineTracks = new Key.Named("TimelineColumns");

    public Option<Part.Navigate> Navigation { get; init; }
    public Option<Bound<float>> Playhead { get; init; }
    public Option<Bound<AxisRange>> Preview { get; init; }
    public Option<Bound<Selection>> Chosen { get; init; }
    public Option<Func<T, View>> Face { get; init; }
    public Func<Lane<T>, Seq<View>> Toggles { get; init; } = static _ => [];
    public Seq<View> Corner { get; init; }
    public Option<(string Start, string End)> Ends { get; init; }
    public Option<Seq<Key>> Follows { get; init; }
    public Seq<Guide> Guides { get; init; } = [new Guide(PhysicalAxis.Horizontal)];
    public Option<Metric> TrackHeight { get; init; }
    public IntervalOverlap Overlap { get; init; } = IntervalOverlap.Closed;

    private Option<Part.Navigate> Scrubbing => Navigation.Map(static navigate => navigate with { Free = [PhysicalAxis.Horizontal] });

    private Seq<View> Needles => Playhead.Bind(static playhead => playhead.Value).Map(Needle).ToSeq();

    // --- [DRAWING]

    public override View Drawn(Context context)
        => (Lanes.Settable, Corner, Lanes.Value.IfNone([])) switch {
            (false, [], [{ Name.Length: 0, Children.IsEmpty: true } lane]) => Scrolled(new Flex(PhysicalAxis.Vertical, Ruled, Track(lane))),
            (_, _, var lanes) => MultiLane(context, lanes),
        };

    private View MultiLane(Context context, Seq<Lane<T>> lanes) {
        Seq<OutlineRow<Lane<T>>> flattened = OutlineRow<Lane<T>>.Flatten(lanes, static lane => lane.Children, static lane => lane.Key, static (lane, _) => !lane.Collapsed).Strict();
        HashMap<Key, OutlineRow<Lane<T>>> byKey = toHashMap(flattened.Map(static row => (row.Key, row)));
        Seq<Key> laneKeys = flattened.Map(static row => row.Key).Strict();
        Key sharedKey = Key.Map(s_timelineTracks.Under).IfNone(s_timelineTracks);
        Tracks columns = new(Sizing.Content, Sizing.Fill) { Shared = Some(sharedKey) };
        float rowHeight = TrackHeight.Map(context.Theme.Points).IfNone(context.Theme.Control);

        View headerRow = new Grid(columns, [Seq<View>(
            new Flex(PhysicalAxis.Horizontal, Corner) { BoxSizing = BoxSizing.Content with { Sticks = PhysicalAxis.Vertical } },
            Scrolled(Ruled))]) {
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Sticks = PhysicalAxis.Vertical },
        };

        View laneList = new List(PhysicalAxis.Vertical, laneKeys, key =>
            byKey.Find(key).Map(row => (View)new Grid(columns, [Seq<View>(Header(row), Scrolled(Track(row.Item)))]) {
                Key = row.Key,
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            }).IfNone(static () => new Layers())) {
            Extent = Some<Metric>(new Metric.Points(float.Max(1f, rowHeight))),
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.Tree },
        };

        return new Flex(PhysicalAxis.Vertical,
            headerRow,
            new Scroll(PhysicalAxis.Vertical, laneList) {
                BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill),
            }.Grown()).Grown();
    }

    private Scroll Scrolled(View view)
        => new(PhysicalAxis.Horizontal, view.Stretched(PhysicalAxis.Horizontal)) {
            Follows = Follows,
            BoxSizing = view.BoxSizing with { Width = Sizing.Fill },
        };

    private View Ruled
        => new Flex(PhysicalAxis.Vertical,
            Scrubbing.Map(navigate => navigate.Overview(Needles) with { Style = new(StyleRole.Lane) }).ToSeq()
            + (Guides.IsEmpty && Playhead.ForAll(static head => !head.Settable) && Navigation.IsNone && Preview.IsNone ? [] : Seq(Ruler))
            + Ends.Map(static ends => (View)new Flex(PhysicalAxis.Horizontal, new Text(ends.Start) { Role = TypeRole.Note },
                new Layers().Stretched(PhysicalAxis.Horizontal), new Text(ends.End) { Role = TypeRole.Note })).ToSeq()
            + Preview.Filter(static preview => preview.Settable).Map(preview => new Plotted(Plane, new Pinned(Plane.Center, new Brush(new Bound<PlotPlane>(
                preview.Key,
                preview.Name,
                preview.Value.Bind(span => Plane.WithDomain(PhysicalAxis.Horizontal, span)),
                edit => preview.Edited(new Edit<AxisRange>(edit.Phase, span =>
                    Plane.WithDomain(PhysicalAxis.Horizontal, span).ToFin(Fault.Of(UIReason.Range, span)).Bind(edit.Change)
                    .Bind(plane => plane.Dimension(PhysicalAxis.Horizontal).Map(static axis => axis.Domain).ToFin(Fault.Of(UIReason.Missing, preview.Key)))))) {
                Settable = true,
            }).Drawn(Plane))) {
                Style = new(StyleRole.Lane),
            }.Stretched(PhysicalAxis.Horizontal)).ToSeq()) {
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Sticks = PhysicalAxis.Vertical },
        };

    private View Ruler
        => new Plotted(Plane, (Preview.Bind(static preview => preview.Value)
            .Map(static span => (View)new Mark(new Figure.Region { First = span }) { Style = new(StyleRole.Selection) }).ToSeq()
            + Playhead.Map(playhead => playhead.Settable ? new Part.Drag<float>(playhead, Grips.Along(Plane, Lens.identity<float>()))
                .Drawn(Plane).Grown() : playhead.Value.Map(Needle).IfNone(() => new Layers())).ToSeq())
            .Map(view => new Pinned(Plane.Center, view))) {
            Style = new(StyleRole.Lane),
            Behavior = Behavior.None with { Part = Scrubbing.Map(static navigate => (Part)navigate) },
            Guides = Guides,
        }.Stretched(PhysicalAxis.Horizontal);

    // --- [LANES]

    private (float Low, float High) VisibleWindow {
        get {
            float span = MathF.Abs(Plane.Axis.Domain.Span);
            float margin = span * 0.25f;
            return (Plane.Axis.Domain.Low - margin, Plane.Axis.Domain.High + margin);
        }
    }

    private Seq<(T Item, int SourceIndex, Cue Cue)> CulledItems(Lane<T> lane) {
        (float winLow, float winHigh) = VisibleWindow;
        Selection selected = Selection.Of(Chosen);
        Seq<(SKRect Bounds, (T Item, int SourceIndex, Cue Cue) Entry)> indexed = lane.Items.Map((item, index) => {
            Cue cue = Timed.Get(item);
            (float low, float high) = cue.Bounds;
            return (new SKRect(low, 0f, high, 1f), (item, index, cue));
        }).Strict();
        SpatialIndex<(T Item, int SourceIndex, Cue Cue)> spatial = SpatialIndex.Of(indexed);
        Seq<(T Item, int SourceIndex, Cue Cue)> queried = spatial.Query(new SKRect(winLow, 0f, winHigh, 1f))
            .Filter(entry => entry.Cue.Overlaps(winLow, winHigh, Overlap)).Strict();
        HashSet<int> included = toHashSet(queried.Map(static entry => entry.SourceIndex));
        Seq<(T Item, int SourceIndex, Cue Cue)> chosenOffscreen = indexed
            .Map(static pair => pair.Entry)
            .Filter(entry => !included.Contains(entry.SourceIndex) && selected.Holds(Identity(entry.Item)));
        return (queried + chosenOffscreen).Strict();
    }

    private Plotted Track(Lane<T> lane) {
        Seq<(T Item, int SourceIndex, Cue Cue)> visible = CulledItems(lane);
        Seq<(Grip Grip, T Item, int SourceIndex, int Handle)> placed = PlacedVisible(visible).Strict();
        HashMap<Key, (Grip Grip, T Item, int SourceIndex, int Handle)> placedByKey = toHashMap(placed.Map(static held => (held.Grip.Key, held)));
        Seq<View> ground = visible.Choose(entry => entry.Cue switch {
            Cue.Clip clip => Some<View>(new Mark(new Figure.Region { First = clip.Span }) {
                Style = new(StyleRole.Card) { States = States(lane, entry.Item) },
            }),
            Cue.Point => None,
        }) + Needles;
        Seq<Pinned> views = lane.Locked
            ? ground.Map(view => new Pinned(Plane.Center, view)) + placed.Filter(static held => held.Handle is 0)
                .Map(held => new Pinned(held.Grip.At, Gripped(lane, held.Item, held.Handle)) { Align = UnitPoint.Center })
            : Seq(new Pinned(Plane.Center, new Part.Drag<Seq<T>>(Items(lane), new Grips<Seq<T>>(
                items => (ReferenceEquals(items, lane.Items) ? placed : PlacedAll(items)).Map(static held => held.Grip),
                (items, targets, _) => (Shifted(items, targets, ReferenceEquals(items, lane.Items) ? placedByKey : toHashMap(PlacedAll(items).Map(static held => (held.Grip.Key, held)))), []))) {
                Chosen = Chosen.Map(chosen => Translated(chosen, placed)),
                Marquee = Marquee.Box,
                Face = (key, _) => placedByKey.Find(key).Map(held => Gripped(lane, held.Item, held.Handle)).IfNone(static () => new Layers()),
            }.Drawn(Plane, ground).Grown()));
        return new Plotted(Plane, views) {
            Key = lane.Key,
            Style = new(StyleRole.Lane),
            BoxSizing = new BoxSizing(Sizing.Fill, TrackHeight.Map<Sizing>(static height => new Sizing.Fixed(height)).IfNone(Sizing.Content)),
            Behavior = Behavior.None with { Part = Scrubbing.Map(static navigate => (Part)navigate) },
            Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = lane.Name },
        };
    }

    private View Gripped(Lane<T> lane, T item, int handle)
        => (handle, Timed.Get(item)) switch {
            (0, Cue.Point point) => Faced(item) with { Style = new(point.Role) { States = States(lane, item) } },
            (0, Cue.Clip) => Faced(item) with { Style = Look.None with { States = States(lane, item) } },
            (_, Cue.Clip or Cue.Point) => new Layers { Style = new(StyleRole.Grip) },
        };

    private View Faced(T item) => Face.Map(face => face(item)).IfNone(static () => new Layers());

    private HashSet<StyleState> States(Lane<T> lane, T item)
        => (lane.Muted, Selection.Of(Chosen).Holds(Identity(item))) switch {
            (true, true) => [StyleState.Muted, StyleState.Chosen],
            (true, false) => [StyleState.Muted],
            (false, true) => [StyleState.Chosen],
            (false, false) => [],
        };

    private Flex Header(OutlineRow<Lane<T>> row)
        => new(PhysicalAxis.Horizontal,
            row.Indented(key => Lanes.Settable ? Some(Changed(key, static lane => lane with { Collapsed = !lane.Collapsed })) : None)
            + Seq(new Text(row.Item.Name) {
                Role = TypeRole.Label, MaxLines = 1, Style = Look.None
                with { States = row.Item.Muted ? [StyleState.Muted] : [] },
            }.Stretched(PhysicalAxis.Horizontal))
            + Toggles(row.Item)
            + Seq<View>(
                Flag(row.Item, new Key.Named("Lock").Under(row.Item.Key), StyleRole.Lock, static lane => lane.Locked, static (lane, locked) => lane with { Locked = locked }),
                Flag(row.Item, new Key.Named("Mute").Under(row.Item.Key), StyleRole.Visibility, static lane => !lane.Muted, static (lane, audible) => lane with { Muted = !audible }))) {
            Style = new(StyleRole.Lane),
            Spoken = Accessible.Derived with {
                Role = AccessRole.TreeItem,
                Label = row.Item.Name,
                Expanded = row.Disclosure.Expanded,
                Collection = new AccessCollection { Level = row.Depth + 1 },
            },
        };

    private Toggle Flag(Lane<T> lane, Key key, StyleRole glyph, Func<Lane<T>, bool> read, Func<Lane<T>, bool, Lane<T>> write)
        => new(new Bound<bool>(key, lane.Name, Some(read(lane)), edit => Lanes.Edited(edit.In<Seq<Lane<T>>>(
            lanes => Found(lanes, lane.Key).Map(read),
            (lanes, on) => Replaced(lanes, lane.Key, held => write(held, on))))) {
            Settable = Lanes.Settable,
        }) {
            Key = key,
            Form = ControlForm.Button,
            Content = [new Layers { Style = new(glyph) }],
        };

    // --- [EDITS]

    private Bound<Seq<T>> Items(Lane<T> lane)
        => new(lane.Key, lane.Name, Some(lane.Items), edit => Lanes.Edited(edit.In<Seq<Lane<T>>>(
            lanes => Found(lanes, lane.Key).Map(static held => held.Items),
            (lanes, items) => Replaced(lanes, lane.Key, held => held with { Items = items })))) {
            Settable = Lanes.Settable && !lane.Locked,
        };

    private IO<Unit> Changed(Key key, Func<Lane<T>, Lane<T>> change) => Lanes.Edited(new Edit<Seq<Lane<T>>>(EditPhase.Commit, lanes => Replaced(lanes, key, change)));

    private static Option<Lane<T>> Found(Seq<Lane<T>> lanes, Key key) => lanes.Find(lane => lane.Key == key) || lanes.Choose(lane => Found(lane.Children, key)).Head;

    private static Fin<Seq<Lane<T>>> Replaced(Seq<Lane<T>> lanes, Key key, Func<Lane<T>, Lane<T>> change)
        => Found(lanes, key).Map(_ => Rewritten(lanes, key, change)).ToFin(Fault.Of(UIReason.Missing, key));

    private static Seq<Lane<T>> Rewritten(Seq<Lane<T>> lanes, Key key, Func<Lane<T>, Lane<T>> change)
        => lanes.Map(lane => lane.Key == key ? change(lane) : lane with { Children = Rewritten(lane.Children, key, change) });

    private Bound<Selection> Translated(Bound<Selection> chosen, Seq<(Grip Grip, T Item, int SourceIndex, int Handle)> placed) {
        HashMap<Key, Option<Key>> handles = toHashMap(placed.Filter(static held => held.Handle is 0).Map(held => (Identity(held.Item), Some(held.Grip.Key))));
        HashMap<Key, Option<Key>> items = toHashMap(placed.Map(held => (held.Grip.Key, Some(Identity(held.Item)))));
        return chosen.Focused(value => Some(value.Renamed(handles)), (_, next) => next.Renamed(items));
    }

    // --- [HANDLES]

    private Seq<T> Shifted(Seq<T> items, Seq<Grip> targets, HashMap<Key, (Grip Grip, T Item, int SourceIndex, int Handle)> placed) {
        HashMap<int, Seq<(int Handle, float To)>> moves = toHashMap(targets
            .Choose(target => placed.Find(target.Key).Map(held => (held.SourceIndex, held.Handle, To: target.At.X)))
            .GroupBy(static move => move.SourceIndex)
            .Select(static group => (group.Key, toSeq(group.Select(static move => (move.Handle, move.To))))));
        return items.Map((item, index) => moves.Find(index).Map(changes => Timed.Set(Timed.Get(item).Moved(changes), item)).IfNone(item));
    }

    private Key HandleKey(T item, int handle) => handle is 0 ? Identity(item) : new Key.Ordinal((uint)handle).Under(Identity(item));

    private Seq<(Grip Grip, T Item, int SourceIndex, int Handle)> PlacedVisible(Seq<(T Item, int SourceIndex, Cue Cue)> visible)
        => visible.Bind(entry => entry.Cue.Handles.Map((along, handle) =>
            (new Grip(HandleKey(entry.Item, handle), new Vector2(along, (float)Fraction.Half)), entry.Item, entry.SourceIndex, handle)));

    private Seq<(Grip Grip, T Item, int SourceIndex, int Handle)> PlacedAll(Seq<T> items)
        => items.Map((item, index) => Timed.Get(item).Handles.Map((along, handle) =>
            (new Grip(HandleKey(item, handle), new Vector2(along, (float)Fraction.Half)), item, index, handle))).Flatten();

    private static View Needle(float at) => new Mark(new Figure.Path([new Vector2(at, (float)Fraction.MinValue), new Vector2(at, (float)Fraction.MaxValue)])) { Style = new(StyleRole.Needle) };
}
