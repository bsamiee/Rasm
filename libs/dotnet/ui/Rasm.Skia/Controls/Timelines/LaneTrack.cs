using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Timelines;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record TimelineFrame(PlotPlane.Track Plane, Option<Interaction.Navigate> Navigate, SequenceDomain Domain, Option<AxisRange> Authored, AxisRange Total) {
    internal PhysicalAxis Along => Plane.Along;
    internal AxisRange Display => Plane.Axis.Domain;
    internal (float Low, float High) Window { get; init; }
    internal HashSet<Key> Selected { get; init; }
    internal Seq<(Seq<Key> Path, float At)> Detents { get; init; }

    internal Vector2 At(float value) => Along.With(Plane.Center, value);

    internal View Spanned(AxisRange span, ElementStyle style) => new View.Mark(Figure.Region.Across(Along, span)) { Inspect = false, Style = style };

    internal View.Plotted Strip(params Seq<View> content) => new(Plane, content.Map(view => new Pinned(Plane.Center, view))) { Style = StyleRole.Lane };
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
        => new View.Plotted(Frame.Plane, ground.Map(view => new Pinned(Frame.Plane.Center, view)) + shown.Map(entry => new Pinned(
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
            (current, targets, modifiers) => (Moved(Read(current), current, targets.Map(target => (target.Key, (double)Frame.Along.Of(target.At))), Scrubber.Snaps(modifiers)), [])) {
            Placed = Timeline.Inserted.Map<Func<Seq<T>, Vector2, Option<Key>, KeyModifiers, Option<(Seq<T> Value, Key Key)>>>(insert => (current, at, _, modifiers) =>
                insert(_lane, Frame.Domain.Quantize(Frame.Along.Of(at), Frame.Display, Frame.Total, Scrubber.Snaps(modifiers)))
                    .Map(item => (current.Add(item), Timeline.Identity(item)))),
            Removed = Some<Func<Seq<T>, Seq<Key>, Option<(Seq<T> Value, HashMap<Key, Option<Key>> Renames)>>>(Removed).Filter(_ => Timeline.Removable),
            Incremented = Some<Func<Seq<T>, Key, int, StepSize, KeyModifiers, Option<Seq<T>>>>((current, key, steps, size, modifiers) =>
                Adjusted(current, key, at => Frame.Domain.StepBy(at, steps, size, Frame.Display, Frame.Total, Scrubber.Snaps(modifiers)))),
            Endpoint = Some<Func<Seq<T>, Key, int, Option<Seq<T>>>>((current, key, sign) =>
                Adjusted(current, key, at => Frame.Domain.EndOf(at, sign, Frame.Display, Frame.Total), sign)),
            Assigned = Some<Func<Seq<T>, Key, double, Option<Seq<T>>>>((current, key, value) =>
                double.IsFinite(value) ? Adjusted(current, key, _ => Frame.Domain.Quantize(value, Frame.Display, Frame.Total), absolute: true) : None),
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

        Option<(Seq<T> Value, HashMap<Key, Option<Key>> Renames)> Removed(Seq<T> current, Seq<Key> keys) {
            CueGrips read = Read(current);
            HashSet<int> orders = toHashSet(keys.Choose(read.Find).Map(static held => held.Order));
            return orders.IsEmpty ? None : Some((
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
