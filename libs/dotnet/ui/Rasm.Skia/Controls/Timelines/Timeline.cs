using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Figures;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Timelines;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface ITimelineView;

public sealed record Lane<T>(Key Key, string Name, Seq<T> Items) where T : notnull {
    public Seq<Lane<T>> Children { get; init; }
    public bool Locked { get; init; }
    public bool Muted { get; init; }
    public bool Collapsed { get; init; }
}

public sealed record Timeline<T>(PlotPlane.Track Plane, Bound<Seq<Lane<T>>> Lanes, Func<T, Key> Identity, Lens<T, Cue> Timed) : View.Component, ITimelineView where T : notnull {
    private static readonly Key s_tracks = new Key.Named(nameof(Tracks));
    private readonly Option<Seq<Guide>> _guides;

    public Option<Interaction.Navigate> Navigation { get; init; }
    public Option<SequenceDomain> Domain { get; init; }
    public Option<Bound<float>> Playhead { get; init; }
    public Option<Bound<AxisRange>> Preview { get; init; }
    public Option<Bound<Selection>> Chosen { get; init; }
    public Option<Func<T, View>> Face { get; init; }
    public Func<Lane<T>, Seq<View>> Toggles { get; init; } = static _ => [];
    public Seq<View> Corner { get; init; }
    public Option<(string Start, string End)> Ends { get; init; }
    public Option<Seq<Key>> Follows { get; init; }
    public Seq<Guide> Guides {
        get => _guides.IfNone(() => [new Guide(Plane.Along)]);
        init => _guides = Some(value);
    }
    public Option<StyleLength> TrackHeight { get; init; }
    public bool IncludeTouchingClips { get; init; } = true;
    public float Overscan { get; init; } = 0.25f;
    public bool SnapToCues { get; init; }
    public Option<Func<Lane<T>, float, Option<T>>> Inserted { get; init; }
    public bool Removable { get; init; }
    public Option<Factor> Fine { get; init; }

    // --- [DRAWING]

    public override View Drawn(Context context) {
        PhysicalAxis along = Plane.Along;
        PhysicalAxis across = along.Cross;
        Seq<Lane<T>> lanes = Lanes.Value.IfNone([]);
        Seq<OutlineRow<Lane<T>>> rows = OutlineRow<Lane<T>>.Flatten(lanes, static lane => lane.Children, static lane => lane.Key, static (lane, _) => !lane.Collapsed).Strict();
        TimelineFrame frame = Framed(rows);
        StyleLength extent = TrackHeight.IfNone(static () => new StyleLength { Controls = 1f });
        Tracks columns = new(Sizing.Content, Sizing.Fill) { Shared = Key.Map(s_tracks.Under).IfNone(s_tracks) };
        Seq<(Key Key, OutlineRow<Lane<T>> Row)> addressed = toSeq(rows.Map(static row => (Key: (Key)new Key.Path(row.Path), Row: row))
            .DistinctBy(static held => held.Key)).Strict();
        HashMap<Key, OutlineRow<Lane<T>>> byKey = toHashMap(addressed);
        View ruler = Ruler(frame, context.Format);
        View header = Section(new Flex(along, Corner) { Wraps = along == PhysicalAxis.Horizontal }, ruler);

        View ScrollAlong(View view) => new Scroll(along, view.Stretched(along)) { Follows = Follows, BoxSizing = view.BoxSizing }.Stretched(along);

        View Track(OutlineRow<Lane<T>> row) => new LaneTrack<T>(this, row, frame).Drawn().Stretched(along);

        View Section(View caption, View track) => along == PhysicalAxis.Horizontal
            ? new Grid(columns, Seq(caption, ScrollAlong(track))).Stretched(along)
            : new Flex(along, caption with { BoxSizing = caption.BoxSizing with { Height = new Sizing.Fixed(extent) } }, ScrollAlong(track)).Stretched(along);

        return (Lanes.Settable, Corner, rows) switch {
            (false, [], [{ Item: { Name.Length: 0, Children.IsEmpty: true } } row])
                => ScrollAlong(new Flex(across, ruler, Track(row))),
            _ => new Flex(across,
                header with { BoxSizing = header.BoxSizing with { Sticks = across } },
                new Scroll(across, new List(across, addressed.Map(static held => held.Key), key =>
                    byKey.Find(key).Map(row => Section(Header(row, context.Format.Culture), Track(row)) with { Key = key }).IfNone(Empty)) {
                    Extent = extent,
                    Spoken = Accessible.Derived with { Role = AccessRole.Tree, Orientation = across },
                }.Stretched(along)).Grown()).Grown(),
        };
    }

    private TimelineFrame Framed(Seq<OutlineRow<Lane<T>>> rows) {
        PhysicalAxis along = Plane.Along;
        Option<Interaction.Navigate> navigate = Navigation.Filter(navigation => navigation.Plane.Value.ForAll(plane => plane.Dimension(along).IsSome)).Map(navigation => {
            Bound<PlotPlane> plane = navigation.Plane.Focused(
                current => current.Dimension(along).Map<PlotPlane>(axis => new PlotPlane.Track(along, axis)),
                (current, next) => current.Over((axis, original) => axis == along ? next.Dimension(along) : Some(original))
                    .ToFin(Fault.Of(SkiaReason.Range, next)));
            return navigation with {
                Free = [along],
                Plane = plane with { Value = plane.Value || plane.Default || Some<PlotPlane>(Plane), Default = plane.Default || Some<PlotPlane>(Plane) },
                Bounds = navigation.Bounds || Domain.Bind(domain => domain.Track(along).ToOption()).Map<PlotPlane>(static track => track),
            };
        });
        Option<AxisRange> authored = Navigation.Bind(static part => part.Bounds).Bind(plane => plane.Dimension(along)).Map(static axis => axis.Domain);
        TimelineFrame frame = new(
            new PlotPlane.Track(along, navigate.Bind(static part => part.Plane.Value).Bind(plane => plane.Dimension(along)).IfNone(Plane.Axis)),
            navigate, Domain.IfNone(SequenceDomain.Continuous.Free), authored,
            (authored || Domain.Bind(static domain => domain.DisplayRange))
                .IfNone(navigate.Bind(static part => part.Plane.Default).Bind(plane => plane.Dimension(along)).IfNone(Plane.Axis).Domain));
        TimelineFrame windowed = frame with { Window = frame.Display.Widened(Overscan), Selected = toHashSet(Selection.Of(Chosen).Ordered) };
        return windowed with {
            Detents = SnapToCues
                ? rows.Bind(row => Visible(Indexed(row.Item), windowed).Bind(entry => entry.Item.Cue.Handles(frame.Display)).Map(at => (row.Path, at))).Strict() : [],
        };
    }

    private Flex Ruler(TimelineFrame frame, QuantityFormat format) {
        PhysicalAxis along = frame.Along;
        Seq<View> marked = Preview.Bind(static preview => preview.Value).Map(span => frame.Spanned(span, StyleRole.Selection)).ToSeq();
        Seq<Guide> guides = _guides.IfNone(() => [frame.Domain.Ruled(along, format)]);
        View strip = Playhead.Match<View>(
            Some: head => new Scrubber(frame.Plane, head) {
                Domain = Domain, Bounds = frame.Total, Navigation = frame.Navigate, Ground = marked, Fine = Fine,
                Detents = frame.Detents.Map(static held => held.At).Distinct().Strict(), Guides = guides,
            },
            None: () => frame.Strip(marked) with { Guides = guides, Behavior = Behavior.None with { Interaction = frame.Navigate.Map<Interaction>(static part => part) } });
        return new Flex(along.Cross,
            frame.Navigate.Map(part => part.Overview(marked + Scrubber.Needle(Playhead, along)) with { Style = StyleRole.Lane }).ToSeq()
            + (guides.IsEmpty && marked.IsEmpty && Playhead.IsNone && frame.Navigate.IsNone ? [] : Seq(strip.Stretched(along)))
            + Ends.Map<View>(ends => new Flex(along, new Text(ends.Start) { Role = TypeRole.Note }, Empty.Stretched(along),
                new Text(ends.End) { Role = TypeRole.Note })).ToSeq()
            + Preview.Filter(static preview => preview.Settable).Map(preview => {
                Bound<PlotPlane> region = preview.Focused(span => frame.Plane.WithDomain(along, span),
                    (_, plane) => plane.Dimension(along).Bind(axis => frame.Domain.Window(axis.Domain.From, axis.Domain.To, frame.Display, frame.Total))
                        .ToFin(Fault.Of(SkiaReason.Range, preview.Key)));
                return frame.Strip(new Brush(region with { Value = region.Value || Some<PlotPlane>(frame.Plane) }).Drawn(frame.Plane)).Stretched(along);
            }).ToSeq());
    }

    // --- [CUES]

    internal KeyedIndex<(T Item, Cue Cue)> Indexed(Lane<T> lane) => KeyedIndex<(T Item, Cue Cue)>.Cached(lane, (Identity, Timed), () => Indexed(lane.Items));

    internal KeyedIndex<(T Item, Cue Cue)> Indexed(Seq<T> items)
        => new(items.Map(item => (Item: item, Cue: Timed.Get(item))), held => Identity(held.Item), static held => held.Cue.Bounds);

    internal Seq<KeyedEntry<(T Item, Cue Cue)>> Visible(KeyedIndex<(T Item, Cue Cue)> index, TimelineFrame frame)
        => index.Query(new SKRect(frame.Window.Low, 0f, frame.Window.High, 0f), frame.Selected)
            .Filter(entry => entry.Item.Cue.Bounds.Exists(box => frame.Selected.Contains(entry.Key) || (entry.Item.Cue is Cue.Point || IncludeTouchingClips
                ? box.Right >= frame.Window.Low && box.Left <= frame.Window.High : box.Right > frame.Window.Low && box.Left < frame.Window.High))).Strict();

    // --- [LANES]

    private Flex Header(OutlineRow<Lane<T>> row, CultureInfo culture) {
        Lane<T> lane = row.Item;
        string name = lane.Name.Length is 0 ? Lanes.Name : lane.Name;
        return new Flex(PhysicalAxis.Horizontal,
            row.Indented(_ => Lanes.Settable ? Some(Lanes.Edited(new Edit<Seq<Lane<T>>>(EditPhase.Commit,
                lanes => Replaced(lanes, row.Path, static held => held with { Collapsed = !held.Collapsed })))) : None, name)
            + Seq(new Text(name) {
                Role = TypeRole.Label, MaxLines = 1, Style = ElementStyle.None with { States = lane.Muted ? [StyleState.Muted] : [] },
            }.Stretched(PhysicalAxis.Horizontal))
            + Toggles(lane)
            + Seq<View>(
                Flag("Lane.Lock", StyleRole.Lock, !lane.Locked, static held => held.Locked, static (held, locked) => held with { Locked = locked }),
                Flag("Lane.Mute", StyleRole.Visibility, lane.Muted, static held => held.Muted, static (held, muted) => held with { Muted = muted }))) {
            Style = StyleRole.Lane,
            Spoken = Accessible.Derived with {
                Role = AccessRole.TreeItem,
                Label = name,
                Expanded = row.Disclosure.Expanded,
                Collection = row.Access(hierarchical: true),
            },
        };

        Toggle Flag(string message, StyleRole glyph, bool inactive, Func<Lane<T>, bool> read, Func<Lane<T>, bool, Fin<Lane<T>>> write) {
            Key key = new Key.Named(message).Under(new Key.Path(row.Path));
            return new(Focused(row, key, Readout.Words.Write(culture, message, ("lane", name)), read, write)) {
                Key = key,
                Kind = ControlKind.Button,
                Content = [new Layers { Style = new(glyph) { States = inactive ? [StyleState.Disabled] : [] } }],
            };
        }
    }

    internal Bound<TValue> Focused<TValue>(OutlineRow<Lane<T>> row, Key key, string name, Func<Lane<T>, TValue> read,
        Func<Lane<T>, TValue, Fin<Lane<T>>> write) where TValue : notnull
        => Lanes.Focused(
            lanes => Found(lanes, row.Path).Map(held => read(held.Lane)),
            (lanes, value) => Replaced(lanes, row.Path, held => write(held, value))) with { Key = key, Name = name, Value = Some(read(row.Item)) };

    private static Fin<Seq<Lane<T>>> Replaced(Seq<Lane<T>> lanes, Seq<Key> path, Func<Lane<T>, Fin<Lane<T>>> change)
        => Found(lanes, path).ToFin(Fault.Of(SkiaReason.Missing, path)).Bind(held => change(held.Lane).Map(held.Replace));

    private static Option<(Lane<T> Lane, Func<Lane<T>, Seq<Lane<T>>> Replace)> Found(Seq<Lane<T>> lanes, Seq<Key> path)
        => path.Head.Bind(key => lanes.Map(static (lane, index) => (Lane: lane, Index: index)).Find(held => held.Lane.Key == key)).Bind(position => {
            Seq<Lane<T>> Replace(Lane<T> next) => lanes.Take(position.Index).Add(next) + lanes.Skip(position.Index + 1);
            return path.Count is 1 ? Some<(Lane<T> Lane, Func<Lane<T>, Seq<Lane<T>>> Replace)>((position.Lane, Replace))
                : Found(position.Lane.Children, path.Tail).Map<(Lane<T>, Func<Lane<T>, Seq<Lane<T>>>)>(held =>
                    (held.Lane, next => Replace(position.Lane with { Children = held.Replace(next) })));
        });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Timeline {
    public static Timeline<T> ReadOnly<T>(Key key, string name, PlotPlane.Track plane, Seq<T> items, Func<T, Key> keyOf, Func<T, Cue> position) where T : notnull
        => new(plane, Bound.ReadOnly<Seq<Lane<T>>>(key, name, [new Lane<T>(key, "", items) { Locked = true }]), keyOf, Lens<T, Cue>.New(position, static _ => identity));

    public static Fin<Timeline<T>> FromDomain<T>(SequenceDomain domain, Bound<Seq<Lane<T>>> lanes, Func<T, Key> identity, Lens<T, Cue> timed,
        Option<PhysicalAxis> along = default) where T : notnull
        => domain.Track(along).Map(plane => new Timeline<T>(plane, lanes, identity, timed) { Domain = domain });

    public static Fin<Timeline<T>> ReadOnly<T>(Key key, string name, SequenceDomain domain, Seq<T> items, Func<T, Key> keyOf, Func<T, Cue> position,
        Option<PhysicalAxis> along = default) where T : notnull
        => domain.Track(along).Map(plane => ReadOnly(key, name, plane, items, keyOf, position) with { Domain = domain });
}
