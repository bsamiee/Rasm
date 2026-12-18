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

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Cue {
    public sealed record Clip(AxisRange Span) : Cue;

    public sealed record Point(float At) : Cue {
        public StyleRole Role { get; init; } = StyleRole.Needle;
    }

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

public sealed record Timeline<T>(PlotPlane.Track Plane, Bound<Seq<Lane<T>>> Lanes, Func<T, Key> Identity, Lens<T, Cue> Timed) : View.Component where T : notnull {

    // --- [STATE]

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

    private Option<Part.Navigate> Scrubbing => Navigation.Map(static navigate => navigate with { Free = [PhysicalAxis.Horizontal] });

    private Seq<View> Needles => Playhead.Bind(static playhead => playhead.Value).Map(Needle).ToSeq();

    // --- [DRAWING]

    public override View Drawn(Context context)
        => (Lanes.Settable, Corner, Lanes.Value.IfNone([])) switch {
            (false, [], [{ Name.Length: 0, Children.IsEmpty: true } lane]) => Scrolled(new Flex(PhysicalAxis.Vertical, Ruled, Track(lane))),
            (_, _, var lanes) => new Scroll(PhysicalAxis.Vertical, new Grid(new Tracks(Sizing.Content, Sizing.Fill),
                Seq(Seq<View>(new Flex(PhysicalAxis.Horizontal, Corner) { BoxSizing = BoxSizing.Content with { Sticks = PhysicalAxis.Vertical } }, Scrolled(Ruled)))
                + OutlineRow<Lane<T>>.Flatten(lanes, static lane => lane.Children, static lane => lane.Key, static (lane, _) => !lane.Collapsed)
                    .Map(row => Seq<View>(Header(row), Scrolled(Track(row.Item))))) {
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
                Spoken = Accessible.Derived with { Role = AccessRole.Tree },
            }).Grown(),
        };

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

    private Plotted Track(Lane<T> lane) {
        Seq<(Grip Grip, T Item, int Index, int Handle)> placed = Placed(lane.Items).Strict();
        Seq<View> ground = lane.Items.Choose(item => Timed.Get(item) switch {
            Cue.Clip clip => Some<View>(new Mark(new Figure.Region { First = clip.Span }) {
                Style = new(StyleRole.Card) { States = States(lane, item) },
            }),
            Cue.Point => None,
        }) + Needles;
        Seq<Pinned> views = lane.Locked
            ? ground.Map(view => new Pinned(Plane.Center, view)) + placed.Filter(static held => held.Handle is 0)
                .Map(held => new Pinned(held.Grip.At, Gripped(lane, held.Item, held.Handle)) { Align = UnitPoint.Center })
            : Seq(new Pinned(Plane.Center, new Part.Drag<Seq<T>>(Items(lane), new Grips<Seq<T>>(
                items => (items == lane.Items ? placed : Placed(items)).Map(static held => held.Grip),
                (items, targets, _) => (Shifted(items, targets, items == lane.Items ? placed : Placed(items).Strict()), []))) {
                Chosen = Chosen.Map(chosen => Translated(chosen, placed)),
                Marquee = Marquee.Box,
                Face = (key, _) => placed.At(key).Map(held => Gripped(lane, held.Item, held.Handle)).IfNone(static () => new Layers()),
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
            (0, Cue.Point point) => Faced(item, point.At, point.At) with { Style = new(point.Role) { States = States(lane, item) } },
            (0, Cue.Clip clip) => Faced(item, clip.Span.Low, clip.Span.High) with { Style = Look.None with { States = States(lane, item) } },
            (_, Cue.Clip or Cue.Point) => new Layers { Style = new(StyleRole.Grip) },
        };

    private View Faced(T item, float low, float high)
        => Face.Filter(_ => high >= Plane.Axis.Domain.Low - MathF.Abs(Plane.Axis.Domain.Span)
            && low <= Plane.Axis.Domain.High + MathF.Abs(Plane.Axis.Domain.Span)).Map(face => face(item))
            .IfNone(() => new Layers());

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
            + Seq<View>(Flag(row.Item, StyleRole.Lock, static lane => lane.Locked, static (lane, locked) => lane with { Locked = locked }),
                Flag(row.Item, StyleRole.Visibility, static lane => !lane.Muted, static (lane, audible) => lane with { Muted = !audible }))) {
            Style = new(StyleRole.Lane),
            Spoken = Accessible.Derived with { Role = AccessRole.TreeItem, Label = row.Item.Name, Expanded = row.Disclosure.Expanded },
        };

    private Toggle Flag(Lane<T> lane, StyleRole glyph, Func<Lane<T>, bool> read, Func<Lane<T>, bool, Lane<T>> write)
        => new(new Bound<bool>(lane.Key, lane.Name, Some(read(lane)), edit => Lanes.Edited(edit.In<Seq<Lane<T>>>(
            lanes => Found(lanes, lane.Key).Map(read),
            (lanes, on) => Replaced(lanes, lane.Key, held => write(held, on))))) {
            Settable = Lanes.Settable,
        }) {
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

    private Bound<Selection> Translated(Bound<Selection> chosen, Seq<(Grip Grip, T Item, int Index, int Handle)> placed) {
        HashMap<Key, Option<Key>> handles = toHashMap(placed.Filter(static held => held.Handle is 0).Map(held => (Identity(held.Item), Some(held.Grip.Key))));
        HashMap<Key, Option<Key>> items = toHashMap(placed.Map(held => (held.Grip.Key, Some(Identity(held.Item)))));
        return chosen.Focused(value => Some(value.Renamed(handles)), (_, next) => next.Renamed(items));
    }

    // --- [HANDLES]

    private Seq<T> Shifted(Seq<T> items, Seq<Grip> targets, Seq<(Grip Grip, T Item, int Index, int Handle)> placed) {
        HashMap<int, Seq<(int Handle, float To)>> moves = toHashMap(targets
            .Choose(target => placed.At(target.Key).Map(held => (held.Index, held.Handle, To: target.At.X)))
            .GroupBy(static move => move.Index)
            .Select(static group => (group.Key, toSeq(group.Select(static move => (move.Handle, move.To))))));
        return items.Map((item, index) => moves.Find(index).Map(changes => Timed.Set(Timed.Get(item).Moved(changes), item)).IfNone(item));
    }

    private Seq<(Grip Grip, T Item, int Index, int Handle)> Placed(Seq<T> items)
        => items.Map((item, index) => Timed.Get(item).Handles.Map((along, handle) =>
            (At: new Vector2(along, (float)Fraction.Half), Item: item, Index: index, Handle: handle))).Flatten()
            .Map(static (held, ordinal) => (new Grip(Grips.Keyed(ordinal), held.At), held.Item, held.Index, held.Handle));

    private static View Needle(float at)
        => new Mark(new Figure.Path([new Vector2(at, (float)Fraction.MinValue), new Vector2(at, (float)Fraction.MaxValue)])) { Style = new(StyleRole.Needle) };
}
