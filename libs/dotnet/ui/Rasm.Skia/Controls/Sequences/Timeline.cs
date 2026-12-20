using System.Numerics;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Sequences;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface ITimelineView;

public closed record Cue {
    public sealed record Clip(AxisRange Span) : Cue;

    public sealed record Point(float At) : Cue {
        public StyleRole Role { get; init; } = StyleRole.Needle;
    }

    internal bool Overlaps(float low, float high, bool includeTouching)
        => this switch {
            Clip clip => includeTouching ? clip.Span.High >= low && clip.Span.Low <= high : clip.Span.High > low && clip.Span.Low < high,
            Point point => point.At >= low && point.At <= high,
        };

    internal Seq<float> Handles
        => this switch {
            Clip clip => [clip.Span.Mid, clip.Span.From, clip.Span.To],
            Point point => [point.At],
        };

    internal Cue Moved(HashMap<int, float> moves)
        => this switch {
            Clip clip => moves.Find(0).Match(
                    Some: at => clip.Span.Shifted(at - clip.Span.Mid),
                    None: () => AxisRange.Validated(moves.Find(1).IfNone(clip.Span.From), moves.Find(2).IfNone(clip.Span.To)).ToOption())
                .Filter(static span => span.From < span.To).Map<Cue>(static span => new Clip(span)).IfNone(clip),
            Point point => point with { At = moves.Find(0).IfNone(point.At) },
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
    public bool IncludeTouchingClips { get; init; } = true;
    public float Overscan { get; init; } = 0.25f;

    private Option<Part.Navigate> Scrubbing => Navigation.Map(navigate => navigate with { Free = [Plane.Along] });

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
        Tracks columns = new(Sizing.Content, Sizing.Fill) { Shared = Key.Map(s_timelineTracks.Under).IfNone(s_timelineTracks) };
        View header = new Grid(columns, Seq<View>(
            new Flex(PhysicalAxis.Horizontal, Corner) { BoxSizing = BoxSizing.Content with { Sticks = PhysicalAxis.Vertical } },
            Scrolled(Ruled))) {
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Sticks = PhysicalAxis.Vertical },
        };
        View rows = new List(PhysicalAxis.Vertical, flattened.Map(static row => row.Key), key => Row(byKey[key])) {
            Extent = Some<Metric>(new Metric.Points(float.Max(1f, TrackHeight.Map(context.Theme.Points).IfNone(context.Theme.Control)))),
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.Tree },
        };
        return new Flex(PhysicalAxis.Vertical, header, new Scroll(PhysicalAxis.Vertical, rows).Grown()).Grown();

        Grid Row(OutlineRow<Lane<T>> row)
            => new(columns, Seq<View>(Header(row), Scrolled(Track(row.Item)))) {
                Key = row.Key,
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            };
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
            + Preview.Filter(static preview => preview.Settable).Map(preview => new Plotted(Plane, new Pinned(Plane.Center, new Brush(preview.Focused(
                span => Plane.WithDomain(Plane.Along, span),
                (_, plane) => plane.Dimension(Plane.Along).Map(static axis => axis.Domain).ToFin(Fault.Of(SkiaReason.Missing, preview.Key)))).Drawn(Plane))) {
                Style = new(StyleRole.Lane),
            }.Stretched(PhysicalAxis.Horizontal)).ToSeq()) {
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Sticks = PhysicalAxis.Vertical },
        };

    private View Ruler
        => new Plotted(Plane, (Preview.Bind(static preview => preview.Value)
            .Map<View>(span => new Mark(Region(span)) { Style = new(StyleRole.Selection) }).ToSeq()
            + Playhead.Map(playhead => playhead.Settable ? new Part.Drag<float>(playhead, Grips.Along(Plane, Lens.identity<float>()))
                .Drawn(Plane).Grown() : playhead.Value.Map(Needle).IfNone(() => new Layers())).ToSeq())
            .Map(view => new Pinned(Plane.Center, view))) {
            Style = new(StyleRole.Lane),
            Behavior = Behavior.None with { Part = Scrubbing.Map(static navigate => (Part)navigate) },
            Guides = Guides,
        }.Stretched(PhysicalAxis.Horizontal);

    // --- [LANES]

    private Plotted Track(Lane<T> lane) {
        AxisRange domain = Plane.Axis.Domain;
        Vector2 center = Plane.Center;
        float margin = float.Abs(domain.Span) * float.Max(Overscan, 0f);
        HashSet<Key> selected = toHashSet(Selection.Of(Chosen).Ordered);
        HashSet<StyleState> states = lane.Muted ? [StyleState.Muted] : [];
        Seq<(Key Key, T Item, Cue Cue)> visible = lane.Items.Map(item => (Key: Identity(item), Item: item, Cue: Timed.Get(item)))
            .Filter(entry => selected.Contains(entry.Key) || entry.Cue.Overlaps(domain.Low - margin, domain.High + margin, IncludeTouchingClips)).Strict();
        Seq<View> ground = visible.Choose(entry => entry.Cue switch {
            Cue.Clip clip => Some<View>(new Mark(Region(clip.Span)) { Style = new(StyleRole.Card) { States = States(entry.Key) } }),
            Cue.Point => None,
        }) + Needles;
        Seq<Pinned> views = lane.Locked || !Lanes.Settable
            ? ground.Map(view => new Pinned(center, view)) + visible.Map(entry => new Pinned(At(entry.Cue.Handles[0]), FaceOf(entry)) { Align = UnitPoint.Center })
            : Seq(new Pinned(center, Editable()));
        return new Plotted(Plane, views) {
            Key = lane.Key,
            Style = new(StyleRole.Lane),
            BoxSizing = new BoxSizing(Sizing.Fill, TrackHeight.Map<Sizing>(static height => new Sizing.Fixed(height)).IfNone(Sizing.Content)),
            Behavior = Behavior.None with { Part = Scrubbing.Map<Part>(static navigate => navigate) },
            Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = lane.Name.Length is 0 ? Lanes.Name : lane.Name },
        };

        HashSet<StyleState> States(Key key) => selected.Contains(key) ? states.TryAdd(StyleState.Chosen) : states;

        Vector2 At(float along) => Plane.Along.With(center, along);

        View FaceOf((Key Key, T Item, Cue Cue) entry) {
            View face = Face.Map(draw => draw(entry.Item)).IfNone(static () => new Layers());
            return face with {
                Style = face.Style with {
                    Role = entry.Cue is Cue.Point point ? point.Role : face.Style.Role,
                    States = face.Style.States.Union(States(entry.Key)),
                },
            };
        }

        View Editable() {
            Seq<(Grip Grip, Key Owner, int Handle)> placed = visible.Bind(entry => Handles(entry.Key, entry.Cue)).Strict();
            HashMap<Key, (Key Owner, int Handle)> indexed = Index(placed);
            HashMap<Key, (Key Key, T Item, Cue Cue)> bodies = toHashMap(visible.Map(static entry => (entry.Key, entry)));
            HashMap<Key, Option<Key>> owners = toHashMap(placed.Filter(static held => held.Handle is not 0).Map(static held => (held.Grip.Key, Some(held.Owner))));
            Bound<Seq<T>> items = Focused(lane, lane.Key, static held => held.Items, static (held, next) => held with { Items = next });
            return new Part.Drag<Seq<T>>(items, new Grips<Seq<T>>(
                current => (current == lane.Items ? placed : Projected(current)).Map(static held => held.Grip),
                (current, targets, _) => (Shifted(current, targets), []))) {
                Chosen = Chosen.Map(chosen => chosen.Focused(static value => Some(value), (_, next) => next.Renamed(owners))),
                Marquee = Marquee.Box,
                Face = (key, _) => bodies.Find(key).Map(FaceOf).IfNone(static () => new Layers { Style = new(StyleRole.Grip) }),
            }.Drawn(Plane, ground).Grown();

            Seq<(Grip Grip, Key Owner, int Handle)> Projected(Seq<T> current) => current.Bind(item => Handles(Identity(item), Timed.Get(item)));

            static HashMap<Key, (Key Owner, int Handle)> Index(Seq<(Grip Grip, Key Owner, int Handle)> entries)
                => toHashMap(entries.Map(static held => (held.Grip.Key, (held.Owner, held.Handle))));

            Seq<T> Shifted(Seq<T> current, Seq<Grip> targets) {
                bool original = current == lane.Items;
                Seq<(Grip Grip, Key Owner, int Handle)> entries = original ? placed : Projected(current).Strict();
                HashMap<Key, (Key Owner, int Handle)> byKey = original ? indexed : Index(entries);
                HashMap<Key, HashMap<int, float>> moves = toHashMap(targets
                    .Choose(target => (byKey.Find(target.Key) || entries.At(target.Key).Map(static entry => (entry.Owner, entry.Handle)))
                        .Map(held => (held.Owner, held.Handle, To: Plane.Along.Of(target.At))))
                    .GroupBy(static move => move.Owner)
                    .Select(static group => (group.Key, toHashMap(group.Select(static move => (move.Handle, move.To))))));
                return current.Map(item => moves.Find(Identity(item)).Map(changes => Timed.Set(Timed.Get(item).Moved(changes), item)).IfNone(item));
            }
        }

        Seq<(Grip Grip, Key Owner, int Handle)> Handles(Key owner, Cue cue)
            => cue.Handles.Map((along, handle) => (new Grip(handle is 0 ? owner : Grips.Keyed(handle).Under(owner), At(along)), owner, handle));
    }

    private Flex Header(OutlineRow<Lane<T>> row)
        => new(PhysicalAxis.Horizontal,
            row.Indented(key => Lanes.Settable ? Some(Changed(key, static lane => lane with { Collapsed = !lane.Collapsed })) : None)
            + Seq(new Text(row.Item.Name) {
                Role = TypeRole.Label, MaxLines = 1, Style = Look.None
                with { States = row.Item.Muted ? [StyleState.Muted] : [] },
            }.Stretched(PhysicalAxis.Horizontal))
            + Toggles(row.Item)
            + Seq<View>(
                Flag(row.Item, nameof(StyleRole.Lock), StyleRole.Lock, static lane => lane.Locked, static (lane, locked) => lane with { Locked = locked }),
                Flag(row.Item, "Mute", StyleRole.Visibility, static lane => !lane.Muted, static (lane, audible) => lane with { Muted = !audible }))) {
            Style = new(StyleRole.Lane),
            Spoken = Accessible.Derived with {
                Role = AccessRole.TreeItem,
                Label = row.Item.Name,
                Expanded = row.Disclosure.Expanded,
                Collection = new AccessSet { Level = row.Depth + 1 },
            },
        };

    private Toggle Flag(Lane<T> lane, string name, StyleRole glyph, Func<Lane<T>, bool> read, Func<Lane<T>, bool, Lane<T>> write) {
        Key key = new Key.Named(name).Under(lane.Key);
        return new(Focused(lane, key, read, write)) {
            Key = key,
            Form = ControlForm.Button,
            Content = [new Layers { Style = new(glyph) }],
        };
    }

    // --- [EDITS]

    private Bound<TValue> Focused<TValue>(Lane<T> lane, Key key, Func<Lane<T>, TValue> read, Func<Lane<T>, TValue, Lane<T>> write) where TValue : notnull
        => new(key, lane.Name, Some(read(lane)), edit => Lanes.Edited(edit.In<Seq<Lane<T>>>(
            lanes => Found(lanes, lane.Key).Map(held => read(held.Lane)),
            (lanes, value) => Replaced(lanes, lane.Key, held => write(held, value))))) {
            Settable = Lanes.Settable,
        };

    private IO<Unit> Changed(Key key, Func<Lane<T>, Lane<T>> change) => Lanes.Edited(new Edit<Seq<Lane<T>>>(EditPhase.Commit, lanes => Replaced(lanes, key, change)));

    private static Fin<Seq<Lane<T>>> Replaced(Seq<Lane<T>> lanes, Key key, Func<Lane<T>, Lane<T>> change)
        => Found(lanes, key).Map(held => held.Replace(change(held.Lane))).ToFin(Fault.Of(SkiaReason.Missing, key));

    private static Option<(Lane<T> Lane, Func<Lane<T>, Seq<Lane<T>>> Replace)> Found(Seq<Lane<T>> lanes, Key key)
        => lanes.Map((lane, index) => {
            Seq<Lane<T>> Replace(Lane<T> next) => lanes.Take(index).Add(next) + lanes.Skip(index + 1);
            return lane.Key == key
                ? Some<(Lane<T>, Func<Lane<T>, Seq<Lane<T>>>)>((lane, Replace))
                : Found(lane.Children, key).Map<(Lane<T>, Func<Lane<T>, Seq<Lane<T>>>)>(held => (held.Lane, next => Replace(lane with { Children = held.Replace(next) })));
        }).Somes().Head;

    private Figure.Region Region(AxisRange span) => Plane.Along.Map(horizontal: new Figure.Region { First = span }, vertical: new Figure.Region { Second = span });

    private View Needle(float at) => new Mark(new Figure.Path([Plane.Along.With(Vector2.Zero, at), Plane.Along.With(Vector2.One, at)])) { Style = new(StyleRole.Needle) };
}

public static class Timeline {
    public static Timeline<T> ReadOnly<T>(Key key, string name, PlotPlane.Track plane, Seq<T> items, Func<T, Key> keyOf, Func<T, Cue> position) where T : notnull
        => new(plane, Bound.ReadOnly<Seq<Lane<T>>>(key, name, [new Lane<T>(key, "", items) { Locked = true }]), keyOf, Lens<T, Cue>.New(position, static _ => identity));
}
