using System.Globalization;
using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Timelines;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Cue {
    public sealed record Clip(AxisRange Span) : Cue;

    public sealed record Point(float At) : Cue {
        public StyleRole Role { get; init; } = StyleRole.Needle;
    }

    internal Option<SKRect> Bounds
        => this switch {
            Clip clip => Some(new SKRect(clip.Span.Low, 0f, clip.Span.High, 0f)),
            Point { At: > float.NegativeInfinity and < float.PositiveInfinity } point => Some(new SKRect(point.At, 0f, point.At, 0f)),
            Point => None,
        };

    internal Seq<float> Handles(AxisRange display)
        => this switch {
            Clip { Span: var span } => [Pivot(span, display), span.From, span.To],
            Point point => [point.At],
        };

    private static float Pivot(AxisRange span, AxisRange display)
        => !display.Contains(span.Mid) && span.High >= display.Low && span.Low <= display.High
            ? (float)(((double)float.Max(span.Low, display.Low) + float.Min(span.High, display.High)) / 2d) : span.Mid;

    internal Cue Moved(HashMap<int, double> targets, AxisRange display, SequenceDomain domain, Option<AxisRange> bounds, bool snap) {
        float Placed(double at) => domain.Quantize(at, display, bounds, snap);
        return this switch {
            Point point => targets.Find(0).Map(at => point with { At = Placed(at) }).IfNone(point),
            Clip { Span: var span } clip => targets.Find(0).Match(
                    Some: at => {
                        double delta = (double)Placed(span.From + (at - Pivot(span, display))) - span.From;
                        (double low, double high) = domain.EditingLimits(bounds);
                        double least = low - span.Low;
                        double most = high - span.High;
                        double shift = least <= most ? double.Clamp(delta, least, most) : 0d;
                        return AxisRange.Validated((float)(span.From + shift), (float)(span.To + shift)).ToOption();
                    },
                    None: () => AxisRange.Validated(Edge(1, 2, span.From, span.To), Edge(2, 1, span.To, span.From))
                        .ToOption().Filter(range => domain.Fits(range) || double.Abs(range.Span) >= double.Abs(span.Span)))
                .Filter(range => float.Sign(range.Span) == float.Sign(span.Span))
                .Map<Cue>(static range => new Clip(range)).IfNone(clip),
        };

        float Edge(int slot, int opposite, float at, float across) {
            (double low, double high) = domain.EditingLimits(bounds);
            double least = double.Min(domain.MinimumSpan, double.Abs((double)at - across));
            return targets.Find(slot).Map(Placed).Map(to => targets.ContainsKey(opposite) ? to
                : at > across ? float.Max(to, float.Max(float.BitIncrement(across), (float)(across + least)))
                : float.Min(to, float.Min(float.BitDecrement(across), (float)(across - least))))
                .Filter(to => to >= (float)low && to <= (float)high).IfNone(at);
        }
    }
}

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

    public Timeline(Key key, string name, PlotPlane.Track plane, Seq<T> items, Func<T, Key> keyOf, Func<T, Cue> timed)
        : this(plane, Bound.ReadOnly<Seq<Lane<T>>>(key, name, [new Lane<T>(key, "", items) { Locked = true }]), keyOf, Lens<T, Cue>.New(timed, static _ => identity)) { }

    // --- [DRAWING]

    public override View Build(BuildContext context) {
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
            navigate, Domain.IfNone(Scale.Free), authored,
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

internal sealed record TimelineFrame(PlotPlane.Track Plane, Option<Interaction.Navigate> Navigate, SequenceDomain Domain, Option<AxisRange> Authored, AxisRange Total) {
    internal PhysicalAxis Along => Plane.Along;
    internal AxisRange Display => Plane.Axis.Domain;
    internal (float Low, float High) Window { get; init; }
    internal HashSet<Key> Selected { get; init; }
    internal Seq<(Seq<Key> Path, float At)> Detents { get; init; }

    internal Vector2 At(float value) => Along.With(Plane.Center, value);

    internal View Spanned(AxisRange span, ElementStyle style) => new View.Mark(Figure.Region.Across(Along, span)) { Inspect = false, Style = style };

    internal View.Plotted Strip(params Seq<View> content) => new(Plane, content.Map<Positioned>(static view => view)) { Style = StyleRole.Lane };
}

internal sealed record LaneTrack<T>(Timeline<T> Timeline, OutlineRow<Lane<T>> Row, TimelineFrame Frame) where T : notnull {
    private sealed record CueGrips(KeyedIndex<(T Item, Cue Cue)> Index, Seq<(Grip Grip, int Order, int Slot)> Handles) {
        private readonly HashMap<Key, (Grip Grip, int Order, int Slot)> _keys = toHashMap(Handles.Map(static held => (held.Grip.Key, held)));

        internal Option<(Grip Grip, int Order, int Slot)> Find(Key key) => _keys.Find(key) || Handles.At(key);
    }

    private readonly Lane<T> _lane = Row.Item;
    private readonly KeyedIndex<(T Item, Cue Cue)> _index = Timeline.Indexed(Row.Item);
    private readonly HashSet<StyleState> _states = Row.Item.Muted ? [StyleState.Muted] : [];

    internal View Drawn() {
        Seq<KeyedEntry<(T Item, Cue Cue)>> shown = Timeline.Visible(_index, Frame);
        Seq<View> ground = shown.Choose(entry => entry.Item.Cue is Cue.Clip clip
            ? Some(Frame.Spanned(clip.Span, new ElementStyle(StyleRole.Card) { States = States(entry.Key) }))
            : None) + Scrubber.Needle(Timeline.Playhead, Frame.Along);
        View content = (_lane.Locked || !Timeline.Lanes.Settable, Timeline.Chosen) switch {
            (false, _) => Editable(shown, ground),
            (true, { IsSome: true }) => new Interaction.Choose(shown.Map(entry => Occurrence(_index, entry)), Timeline.Chosen).Drawn(member => Faces(shown, ground, member)),
            _ => Faces(shown, ground, static (face, key) => face with { Key = key }),
        };
        Sizing extent = Timeline.TrackHeight.Map<Sizing>(static height => new Sizing.Fixed(height)).IfNone(Sizing.Content);
        return Frame.Strip(content) with {
            BoxSizing = Frame.Along.Map(horizontal: new BoxSizing(Sizing.Fill, extent), vertical: new BoxSizing(extent, Sizing.Fill)),
            Behavior = Behavior.None with { Interaction = Frame.Navigate.Map<Interaction>(static part => part) },
            Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = _lane.Name.Length is 0 ? Timeline.Lanes.Name : _lane.Name },
        };
    }

    // --- [FACES]

    private HashSet<StyleState> States(Key key) => Frame.Selected.Contains(key) ? _states.TryAdd(StyleState.Chosen) : _states;

    private View Faced(KeyedEntry<(T Item, Cue Cue)> entry) {
        View face = Timeline.Face.Map(draw => draw(entry.Item.Item)).IfNone(View.Empty);
        return face with {
            Style = face.Style with {
                Role = entry.Item.Cue is Cue.Point point ? Some(point.Role) : face.Style.Role,
                States = face.Style.States + States(entry.Key),
            },
        };
    }

    private View Faces(Seq<KeyedEntry<(T Item, Cue Cue)>> shown, Seq<View> ground, Func<View, Key, View> member)
        => new View.Plotted(Frame.Plane, ground.Map<Positioned>(static view => view) + shown.Map(entry => new Positioned(
            Frame.At(entry.Item.Cue is Cue.Clip clip ? clip.Span.Mid : entry.Item.Cue.Handles(Frame.Display)[0]),
            member(Faced(entry), Occurrence(_index, entry))) { Align = UnitPoint.Center })).Grown();

    private static Key Occurrence(KeyedIndex<(T Item, Cue Cue)> index, KeyedEntry<(T Item, Cue Cue)> entry)
        => index.OrdersOf(entry.Key).Head.Exists(first => first != entry.Order) ? new Key.Position((uint)entry.Order).Under(entry.Key) : entry.Key;

    // --- [EDITING]

    private View Editable(Seq<KeyedEntry<(T Item, Cue Cue)>> visible, Seq<View> ground) {
        CueGrips shown = Gripped(_index, visible);
        HashMap<Key, Option<Key>> owners = toHashMap(shown.Handles.Map(held => (held.Grip.Key, Some(_index.Entries[held.Order].Key))));
        Bound<Seq<T>> items = Timeline.Focused(Row, new Key.Path(Row.Path), _lane.Name, static held => held.Items, Reconciled);
        return new Interaction.Drag<Seq<T>>(items, new Grips<Seq<T>>(
            current => Read(current).Handles.Map(static held => held.Grip),
            (current, targets, modifiers) => Moved(Read(current), current, targets.Map(target => (target.Key, (double)Frame.Along.Of(target.At))), modifiers.StepSize != StepSize.Fine)) {
            Placed = Timeline.Inserted.Map<Func<Seq<T>, Vector2, Option<Key>, KeyModifiers, Option<(Seq<T> Value, Key Key)>>>(insert => (current, at, _, modifiers) =>
                insert(_lane, Frame.Domain.Quantize(Frame.Along.Of(at), Frame.Display, Frame.Total, modifiers.StepSize != StepSize.Fine))
                    .Map(item => (current.Add(item), Timeline.Identity(item)))),
            Removed = Some<Func<Seq<T>, Seq<Key>, Option<GripEdit<Seq<T>>>>>(Removed).Filter(_ => Timeline.Removable),
            Adjusted = Some((Seq<T> current, Key key, Adjustment change) => change switch {
                Adjustment.Step step => Adjusted(current, key, at => Frame.Domain.StepBy(at, step.Count, step.StepSize, Frame.Display, Frame.Total, step.StepSize != StepSize.Fine)),
                Adjustment.End end => Adjusted(current, key, at => Frame.Domain.EndOf(at, end.Sign, Frame.Display, Frame.Total), end.Sign),
                Adjustment.Number number => Adjusted(current, key, _ => Frame.Domain.Quantize(number.Value, Frame.Display, Frame.Total), absolute: true),
            }),
        }) {
            Chosen = Timeline.Chosen.Map(chosen => chosen.Focused(static value => Some(value), (_, next) => next.Renamed(owners))),
            Marquee = Marquee.Box,
            Fine = Timeline.Fine,
            Detents = (Frame.Detents.Filter(held => held.Path != Row.Path).Map(static held => held.At)
                + Timeline.Playhead.Filter(_ => Timeline.SnapToCues).Bind(static head => head.Value).ToSeq()).Distinct().Map(Frame.At).Strict(),
            Face = (key, _) => shown.Find(key).Filter(static held => held.Slot is 0)
                .Map(held => Faced(_index.Entries[held.Order])).IfNone(static () => new View.Layers { Style = StyleRole.Grip }),
        }.Drawn(Frame.Plane, ground).Grown();

        CueGrips Read(Seq<T> current) {
            KeyedIndex<(T Item, Cue Cue)> source = current == _lane.Items ? _index : Timeline.Indexed(current);
            return ReferenceEquals(source, _index) ? shown : Gripped(source, Timeline.Visible(source, Frame));
        }

        Option<Seq<T>> Adjusted(Seq<T> current, Key key, Func<float, float> move, int end = 0, bool absolute = false) {
            CueGrips read = Read(current);
            return from held in read.Find(key)
                   let at = Frame.Along.Of(held.Grip.At)
                   let reference = (held.Slot, read.Index.Entries[held.Order].Item.Cue, absolute) switch {
                       (0, Cue.Clip clip, false) => end switch { < 0 => clip.Span.Low, > 0 => clip.Span.High, _ => clip.Span.From },
                       (_, Cue.Clip or Cue.Point, _) => at,
                   }
                   select Moved(read, current, Seq((key, (double)at + move(reference) - reference)), snap: false);
        }

        Option<GripEdit<Seq<T>>> Removed(Seq<T> current, Seq<Key> keys) {
            CueGrips read = Read(current);
            HashSet<int> orders = toHashSet(keys.Choose(read.Find).Map(static held => held.Order));
            return orders.IsEmpty ? None : Some(new GripEdit<Seq<T>>(
                current.Map((item, order) => orders.Contains(order) ? Option<T>.None : Some(item)).Somes().Strict(),
                toHashMap(toSeq(orders).Map(order => read.Index.Entries[order].Key).Distinct()
                    .Filter(key => read.Index.OrdersOf(key).ForAll(orders.Contains)).Map(static key => (key, Option<Key>.None)))));
        }
    }

    private CueGrips Gripped(KeyedIndex<(T Item, Cue Cue)> source, Seq<KeyedEntry<(T Item, Cue Cue)>> visible)
        => new(source, visible.Bind(entry => {
            Key owner = Occurrence(source, entry);
            return entry.Item.Cue.Handles(Frame.Display).Map((position, handle) =>
                (Grip: new Grip(handle is 0 ? owner : Grips.Keyed(handle).Under(owner), Frame.At(position)), entry.Order, Slot: handle));
        }).Strict());

    private Seq<T> Moved(CueGrips read, Seq<T> current, Seq<(Key Key, double At)> targets, bool snap) {
        HashMap<int, HashMap<int, double>> changes = targets.Choose(target => read.Find(target.Key).Map(held => (held.Order, held.Slot, target.At)))
            .Fold(HashMap<int, HashMap<int, double>>(), static (edits, held) =>
                edits.AddOrUpdate(held.Order, positions => positions.AddOrUpdate(held.Slot, held.At), HashMap((held.Slot, held.At))));
        return changes.IsEmpty ? current : current.Map((item, order) => changes.Find(order).Map(positions =>
            Timeline.Timed.Set(read.Index.Entries[order].Item.Cue.Moved(positions, Frame.Display, Frame.Domain, Frame.Authored, snap), item)).IfNone(item)).Strict();
    }

    private Fin<Lane<T>> Reconciled(Lane<T> current, Seq<T> next) {
        return current.Items == _lane.Items ? current with { Items = next } : Joined(Timeline.Indexed(current.Items), Timeline.Indexed(next));

        Fin<Lane<T>> Joined(KeyedIndex<(T Item, Cue Cue)> actual, KeyedIndex<(T Item, Cue Cue)> edited) {
            Seq<Key> affected = _index.Entries.Map(static entry => entry.Key).Distinct().Filter(key =>
                _index.OrdersOf(key).Map(order => _index.Entries[order].Item.Cue)
                != edited.OrdersOf(key).Map(order => edited.Entries[order].Item.Cue)).Strict();
            HashSet<Key> keys = toHashSet(affected);
            return from unique in Fault.Unless(
                       affected.ForAll(key => _index.OrdersOf(key).Count is 1 && actual.OrdersOf(key).Count <= 1 && edited.OrdersOf(key).Count <= 1),
                       SkiaReason.Repeated, affected)
                   select current with {
                       Items = (actual.Entries.Choose(entry => keys.Contains(entry.Key)
                               ? edited.OrdersOf(entry.Key).Head.Map(order => Timeline.Timed.Set(edited.Entries[order].Item.Cue, entry.Item.Item))
                               : Some(entry.Item.Item))
                           + edited.Entries.Filter(entry => _index.OrdersOf(entry.Key).IsEmpty && actual.OrdersOf(entry.Key).IsEmpty).Map(static entry => entry.Item.Item)).Strict(),
                   };
        }
    }
}
