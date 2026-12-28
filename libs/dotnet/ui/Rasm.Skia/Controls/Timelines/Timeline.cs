using System.Globalization;
using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Timelines;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface ITimelineView;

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

public sealed record Lane<T>(Key Key, string Name, Seq<T> Items) where T : notnull {
    public Seq<Lane<T>> Children { get; init; }
    public bool Locked { get; init; }
    public bool Muted { get; init; }
    public bool Collapsed { get; init; }
}

public sealed record Timeline<T>(PlotPlane.Track Plane, Bound<Seq<Lane<T>>> Lanes, Func<T, Key> Identity, Lens<T, Cue> Timed) : View.Component, ITimelineView where T : notnull {
    private sealed record CueGrips(SequenceIndex<(T Item, Cue Cue)> Index, Seq<(Grip Grip, int Order, int Slot)> Handles) {
        private readonly HashMap<Key, (Grip Grip, int Order, int Slot)> _keys = toHashMap(Handles.Map(static held => (held.Grip.Key, held)));

        internal Option<(Grip Grip, int Order, int Slot)> Find(Key key) => _keys.Find(key) || Handles.At(key);
    }

    private static readonly Key s_tracks = new Key.Named(nameof(Tracks));
    private readonly Option<Seq<Guide>> _guides;

    public Option<Part.Navigate> Navigation { get; init; }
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
    public bool Removable { get; init; }
    public Option<Factor> Fine { get; init; }

    // --- [DRAWING]

    public override View Drawn(Context context) {
        PhysicalAxis along = Plane.Along;
        PhysicalAxis across = along.Cross;
        Option<Part.Navigate> navigate = Navigation.Filter(navigation => navigation.Plane.Value.ForAll(plane => plane.Dimension(along).IsSome)).Map(navigation => {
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
        PlotPlane.Track display = new(along, navigate.Bind(static part => part.Plane.Value).Bind(plane => plane.Dimension(along)).IfNone(Plane.Axis));
        SequenceDomain domain = Domain.IfNone(SequenceDomain.Continuous.Free);
        Option<AxisRange> authored = Navigation.Bind(static part => part.Bounds).Bind(plane => plane.Dimension(along)).Map(static axis => axis.Domain);
        AxisRange total = SequenceProjection.Total(authored, Domain,
            navigate.Bind(static part => part.Plane.Default).Bind(plane => plane.Dimension(along)).IfNone(Plane.Axis).Domain);
        (float low, float high) = SequenceProjection.Expanded(display.Axis.Domain, Overscan);
        HashSet<Key> selected = toHashSet(Selection.Of(Chosen).Ordered);
        Seq<Lane<T>> lanes = Lanes.Value.IfNone([]);
        Seq<OutlineRow<Lane<T>>> rows = OutlineRow<Lane<T>>.Flatten(lanes, static lane => lane.Children, static lane => lane.Key, static (lane, _) => !lane.Collapsed).Strict();
        StyleLength extent = TrackHeight.IfNone(() => new StyleLength(context.Theme.Control));
        Tracks columns = new(Sizing.Content, Sizing.Fill) { Shared = Key.Map(s_tracks.Under).IfNone(s_tracks) };
        View ruler = Ruler(display, navigate, domain, total, SnapToCues && Playhead.Exists(static head => head.Settable)
            ? rows.Bind(row => Visible(Indexed(row.Item), low, high, []).Bind(entry => entry.Item.Cue.Handles(display.Axis.Domain)))
                .Distinct().Map(value => along.With(display.Center, value)).Strict()
            : []);
        Seq<(Key Key, OutlineRow<Lane<T>> Row)> addressed = toSeq(rows.Map(static row => (Key: (Key)new Key.Path(row.Path), Row: row))
            .DistinctBy(static held => held.Key)).Strict();
        HashMap<Key, OutlineRow<Lane<T>>> byKey = toHashMap(addressed);
        View header = Section(new Flex(along, Corner) { Wraps = along == PhysicalAxis.Horizontal }, ruler);

        View ScrollAlong(View view) => new Scroll(along, view.Stretched(along)) { Follows = Follows, BoxSizing = view.BoxSizing }.Stretched(along);

        View TrackOf(OutlineRow<Lane<T>> row) => Track(row, display, navigate, domain, authored, total, low, high, selected).Stretched(along);

        View Section(View caption, View track) => along == PhysicalAxis.Horizontal
            ? new Grid(columns, Seq(caption, ScrollAlong(track))).Stretched(along)
            : new Flex(along, caption with { BoxSizing = caption.BoxSizing with { Height = new Sizing.Fixed(extent) } }, ScrollAlong(track)).Stretched(along);

        return (Lanes.Settable, Corner, rows) switch {
            (false, [], [{ Item: { Name.Length: 0, Children.IsEmpty: true } } row])
                => ScrollAlong(new Flex(across, ruler, TrackOf(row))),
            _ => new Flex(across,
                header with { BoxSizing = header.BoxSizing with { Sticks = across } },
                new Scroll(across, new List(across, addressed.Map(static held => held.Key), key =>
                    byKey.Find(key).Map(row => Section(Header(row, context.Format.Culture), TrackOf(row)) with { Key = key }).IfNone(Empty)) {
                    Extent = extent,
                    Spoken = Accessible.Derived with { Role = AccessRole.Tree, Orientation = across },
                }.Stretched(along)).Grown()).Grown(),
        };
    }

    private Flex Ruler(PlotPlane.Track track, Option<Part.Navigate> navigate, SequenceDomain domain, AxisRange bounds, Seq<Vector2> detents) {
        PhysicalAxis along = track.Along;
        Seq<View> marked = Preview.Bind(static preview => preview.Value).Map<View>(span => new Mark(SequenceProjection.Region(along, span)) {
            Inspect = false, Style = StyleRole.Selection,
        }).ToSeq();
        Seq<View> ground = marked + Playhead.Map(head => SequenceProjection.Seek(track, head, domain, bounds, Fine, detents)).ToSeq();
        return new Flex(along.Cross,
            navigate.Map(part => part.Overview(marked + SequenceProjection.Needle(Playhead, along)) with { Style = StyleRole.Lane }).ToSeq()
            + (Guides.IsEmpty && ground.IsEmpty && navigate.IsNone ? [] : Seq((SequenceProjection.Strip(track, StyleRole.Lane, ground) with {
                Behavior = Behavior.None with { Part = navigate.Map<Part>(static part => part) },
                Guides = Guides,
            }).Stretched(along)))
            + Ends.Map<View>(ends => new Flex(along, new Text(ends.Start) { Role = TypeRole.Note }, Empty.Stretched(along),
                new Text(ends.End) { Role = TypeRole.Note })).ToSeq()
            + Preview.Filter(static preview => preview.Settable).Map(preview => {
                Bound<PlotPlane> region = preview.Focused(span => track.WithDomain(along, span),
                    (_, plane) => plane.Dimension(along).Bind(axis => domain.Window(axis.Domain.From, axis.Domain.To, track.Axis.Domain, bounds))
                        .ToFin(Fault.Of(SkiaReason.Range, preview.Key)));
                return SequenceProjection.Strip(track, StyleRole.Lane,
                    new Brush(region with { Value = region.Value || Some<PlotPlane>(track) }).Drawn(track)).Stretched(along);
            }).ToSeq());
    }

    private Plotted Track(OutlineRow<Lane<T>> row, PlotPlane.Track track, Option<Part.Navigate> navigate, SequenceDomain domain, Option<AxisRange> authored,
        AxisRange total, float low, float high, HashSet<Key> selected) {
        Lane<T> lane = row.Item;
        AxisRange display = track.Axis.Domain;
        SequenceIndex<(T Item, Cue Cue)> index = Indexed(lane);
        Seq<SequenceEntry<(T Item, Cue Cue)>> window = Visible(index, low, high, selected);
        Vector2 center = track.Center;
        Vector2 At(float value) => track.Along.With(center, value);
        HashSet<StyleState> laneStates = lane.Muted ? [StyleState.Muted] : [];
        HashSet<StyleState> States(Key key) => selected.Contains(key) ? laneStates.TryAdd(StyleState.Chosen) : laneStates;
        View FaceOf(T item, Cue cue, Key key) {
            View face = Face.Map(draw => draw(item)).IfNone(Empty);
            return face with {
                Style = face.Style with { Role = cue is Cue.Point point ? Some(point.Role) : face.Style.Role, States = face.Style.States + States(key) },
            };
        }

        Seq<View> ground = window.Choose(entry => entry.Item.Cue is Cue.Clip clip
            ? Some<View>(new Mark(SequenceProjection.Region(track.Along, clip.Span)) { Inspect = false, Style = new(StyleRole.Card) { States = States(entry.Key) } })
            : None) + SequenceProjection.Needle(Playhead, track.Along);
        View Faces(Func<View, Key, View> decorate) {
            Seq<Pinned> faces = window.Map(entry => {
                Cue cue = entry.Item.Cue;
                return new Pinned(At(cue is Cue.Clip clip ? clip.Span.Mid : cue.Handles(display)[0]),
                    decorate(FaceOf(entry.Item.Item, cue, entry.Key), Occurrence(index, entry.Key, entry.Order))) { Align = UnitPoint.Center };
            });
            return new Plotted(track, ground.Map(view => new Pinned(center, view)) + faces).Grown();
        }

        View content = (lane.Locked || !Lanes.Settable, Chosen) switch {
            (false, _) => Editable(),
            (true, { IsSome: true }) => new Part.Choose(window.Map(entry => Occurrence(index, entry.Key, entry.Order)), Chosen).Drawn(Faces),
            _ => Faces(static (face, key) => face with { Key = key }),
        };
        Sizing extent = TrackHeight.Map<Sizing>(static height => new Sizing.Fixed(height)).IfNone(Sizing.Content);
        return SequenceProjection.Strip(track, StyleRole.Lane, content) with {
            BoxSizing = track.Along.Map(horizontal: new BoxSizing(Sizing.Fill, extent), vertical: new BoxSizing(extent, Sizing.Fill)),
            Behavior = Behavior.None with { Part = navigate.Map<Part>(static part => part) },
            Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = lane.Name.Length is 0 ? Lanes.Name : lane.Name },
        };

        View Editable() {
            CueGrips shown = Project(index, window);
            Bound<Seq<T>> items = Focused(row, new Key.Path(row.Path), lane.Name, static held => held.Items, Reconciled);
            HashMap<Key, Option<Key>> owners = toHashMap(shown.Handles.Map(held => (held.Grip.Key, Some(index.Entries[held.Order].Key))));
            Grips<Seq<T>> grips = new(
                current => Projected(current).Handles.Map(static held => held.Grip),
                (current, targets, modifiers) => (Apply(Projected(current), current, targets.Map(target => (target.Key, (double)track.Along.Of(target.At))),
                    !modifiers.HasFlag(KeyModifiers.Option)), [])) {
                Incremented = Some<Func<Seq<T>, Key, int, Gear, KeyModifiers, Option<Seq<T>>>>((current, key, steps, gear, modifiers) =>
                    Adjust(current, key, at => domain.StepBy(at, steps, gear, display, total, snap: !modifiers.HasFlag(KeyModifiers.Option)))),
                Endpoint = Some<Func<Seq<T>, Key, int, Option<Seq<T>>>>((current, key, sign) =>
                    Adjust(current, key, at => domain.EndOf(at, sign, display, total), sign)),
                Assigned = Some<Func<Seq<T>, Key, double, Option<Seq<T>>>>((current, key, value) =>
                    double.IsFinite(value) ? Adjust(current, key, _ => domain.Quantize(value, display, total), absolute: true) : None),
            };
            return new Part.Drag<Seq<T>>(items, grips with {
                Removed = Some<Func<Seq<T>, Seq<Key>, Option<(Seq<T> Value, HashMap<Key, Option<Key>> Renames)>>>(Remove).Filter(_ => Removable),
            }) {
                Chosen = Chosen.Map(chosen => chosen.Focused(static value => Some(value), (_, next) => next.Renamed(owners))),
                Marquee = Marquee.Box,
                Fine = Fine,
                Face = (key, _) => shown.Find(key).Filter(static held => held.Slot is 0)
                    .Map(held => index.Entries[held.Order])
                    .Map(entry => FaceOf(entry.Item.Item, entry.Item.Cue, entry.Key)).IfNone(static () => new Layers { Style = StyleRole.Grip }),
            }.Drawn(track, ground).Grown();

            Fin<Lane<T>> Reconciled(Lane<T> current, Seq<T> next) {
                return current.Items == lane.Items ? current with { Items = next } : Joined(Build(current.Items), Build(next));

                Fin<Lane<T>> Joined(SequenceIndex<(T Item, Cue Cue)> actual, SequenceIndex<(T Item, Cue Cue)> edited) {
                    Seq<Key> affected = index.Entries.Map(static entry => entry.Key).Distinct().Filter(key =>
                        index.OrdersOf(key).Map(order => index.Entries[order].Item.Cue)
                        != edited.OrdersOf(key).Map(order => edited.Entries[order].Item.Cue)).Strict();
                    HashSet<Key> keys = toHashSet(affected);
                    return from unique in Fault.Unless(
                               affected.ForAll(key => index.OrdersOf(key).Count is 1 && actual.OrdersOf(key).Count <= 1 && edited.OrdersOf(key).Count <= 1),
                               SkiaReason.Repeated, affected)
                           select current with {
                               Items = actual.Entries.Choose(entry => keys.Contains(entry.Key)
                                   ? edited.OrdersOf(entry.Key).Head.Map(order => Timed.Set(edited.Entries[order].Item.Cue, entry.Item.Item))
                                   : Some(entry.Item.Item)).Strict(),
                           };
                }
            }

            CueGrips Project(SequenceIndex<(T Item, Cue Cue)> source, Seq<SequenceEntry<(T Item, Cue Cue)>> visible)
                => new(source, visible.Bind(entry => {
                    Key owner = Occurrence(source, entry.Key, entry.Order);
                    return entry.Item.Cue.Handles(display).Map((position, handle) =>
                        (Grip: new Grip(handle is 0 ? owner : Grips.Keyed(handle).Under(owner), At(position)), entry.Order, Slot: handle));
                }).Strict());

            CueGrips Projected(Seq<T> current) {
                SequenceIndex<(T Item, Cue Cue)> source = current == lane.Items ? index : Build(current);
                return source == index ? shown : Project(source, Visible(source, low, high, selected));
            }

            Seq<T> Apply(CueGrips projected, Seq<T> current, Seq<(Key Key, double At)> targets, bool snap) {
                HashMap<int, HashMap<int, double>> changes = targets.Choose(target => projected.Find(target.Key).Map(held => (held.Order, held.Slot, target.At)))
                    .Fold(HashMap<int, HashMap<int, double>>(), static (edits, held) =>
                        edits.AddOrUpdate(held.Order, positions => positions.AddOrUpdate(held.Slot, held.At), HashMap((held.Slot, held.At))));
                return changes.IsEmpty ? current : current.Map((item, order) => changes.Find(order).Map(positions =>
                    Timed.Set(projected.Index.Entries[order].Item.Cue.Moved(positions, display, domain, authored, snap), item)).IfNone(item)).Strict();
            }

            Option<Seq<T>> Adjust(Seq<T> current, Key key, Func<float, float> move, int end = 0, bool absolute = false) {
                CueGrips projected = Projected(current);
                return from held in projected.Find(key)
                       let at = track.Along.Of(held.Grip.At)
                       let reference = (held.Slot, projected.Index.Entries[held.Order].Item.Cue, absolute) switch {
                           (0, Cue.Clip clip, false) => end switch { < 0 => clip.Span.Low, > 0 => clip.Span.High, _ => clip.Span.From },
                           (_, Cue.Clip or Cue.Point, _) => at,
                       }
                       select Apply(projected, current, Seq((key, (double)at + move(reference) - reference)), snap: false);
            }

            Option<(Seq<T> Value, HashMap<Key, Option<Key>> Renames)> Remove(Seq<T> current, Seq<Key> keys) {
                CueGrips projected = Projected(current);
                HashSet<int> orders = toHashSet(keys.Choose(projected.Find).Map(static held => held.Order));
                return orders.IsEmpty ? None : Some((
                    current.Map((item, order) => orders.Contains(order) ? Option<T>.None : Some(item)).Somes().Strict(),
                    toHashMap(toSeq(orders).Map(order => projected.Index.Entries[order].Key).Distinct()
                        .Filter(key => projected.Index.OrdersOf(key).ForAll(orders.Contains)).Map(static key => (key, Option<Key>.None)))));
            }
        }
    }

    // --- [CUES]

    private SequenceIndex<(T Item, Cue Cue)> Indexed(Lane<T> lane)
        => SequenceIndex<(T Item, Cue Cue)>.Cached(lane, (Identity, Timed), () => Build(lane.Items));

    private SequenceIndex<(T Item, Cue Cue)> Build(Seq<T> items)
        => new(items.Map(item => (Item: item, Cue: Timed.Get(item))), held => Identity(held.Item), static held => held.Cue.Bounds);

    private Seq<SequenceEntry<(T Item, Cue Cue)>> Visible(SequenceIndex<(T Item, Cue Cue)> index, float low, float high, HashSet<Key> selected)
        => index.Query(new SKRect(low, 0f, high, 0f), selected)
            .Filter(entry => entry.Item.Cue.Bounds.Exists(box => selected.Contains(entry.Key) || (entry.Item.Cue is Cue.Point || IncludeTouchingClips
                ? box.Right >= low && box.Left <= high : box.Right > low && box.Left < high))).Strict();

    private static Key Occurrence(SequenceIndex<(T Item, Cue Cue)> index, Key key, int order)
        => index.OrdersOf(key).Head.Exists(first => first != order) ? new Key.Position((uint)order).Under(key) : key;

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

    private Bound<TValue> Focused<TValue>(OutlineRow<Lane<T>> row, Key key, string name, Func<Lane<T>, TValue> read,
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
