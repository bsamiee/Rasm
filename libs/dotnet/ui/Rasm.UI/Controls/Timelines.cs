using System.Numerics;
using Rasm.UI.Automation;
using Rasm.UI.Controls.Primitives;
using Rasm.UI.Layout;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record Timing {
    private Timing(StyleRole role) => Role = role;

    internal StyleRole Role { get; }

    internal Timing Moved(Seq<(int Handle, float To)> moves)
        => Switch(
            moves,
            clip: static (held, clip) => held.Find(static move => move.Handle is 0).Match(
                Some: body => clip.Span.Shifted(body.To - clip.Span.Mid),
                None: () => AxisRange.Validated(
                    held.Filter(static move => move.Handle is 1).Last.Map(static move => move.To).IfNone(clip.Span.From),
                    held.Filter(static move => move.Handle is not 0 and not 1).Last.Map(static move => move.To).IfNone(clip.Span.To)).ToOption())
                .Filter(static span => span.From < span.To).Map(static span => (Timing)new Clip(span)).IfNone(clip),
            point: static (held, point) => held.Last.Map(move => (Timing)(point with { At = move.To })).IfNone(point));

    public sealed record Clip(AxisRange Span) : Timing(StyleRole.Card);

    public sealed record Point(float At, StyleRole Role) : Timing(Role);
}

public sealed record Lane<TItem>(Key Key, string Label, Seq<TItem> Items) where TItem : notnull {
    public Seq<Lane<TItem>> Children { get; init; }
    public bool Locked { get; init; }
    public bool Muted { get; init; }
    public bool Collapsed { get; init; }
}

public sealed record Timeline<TItem>(PlotPlane.Track Plane, Seq<Lane<TItem>> Lanes, Func<TItem, Key> Keyed, Lens<TItem, Timing> Timed, Func<Edit<Lane<TItem>>, IO<Unit>> Edited) where TItem : notnull {

    // --- [STATE]

    public Option<Part.Viewport> Navigation { get; init; }
    public Option<float> Playhead { get; init; }
    public Option<Func<Edit<float>, IO<Unit>>> Scrubbed { get; init; }
    public Option<AxisRange> Preview { get; init; }
    public Option<Func<Edit<AxisRange>, IO<Unit>>> Previewed { get; init; }
    public Selection Selection { get; init; } = Selection.Unselected;
    public Func<Edit<Selection>, IO<Unit>> Selected { get; init; } = static _ => IO.pure(unit);
    public Option<Func<TItem, View>> Face { get; init; }
    public Func<Lane<TItem>, Seq<View>> Toggles { get; init; } = static _ => [];
    public Seq<View> Corner { get; init; }

    // --- [DRAWING]

    public View Drawn {
        get {
            Option<Part.Viewport> navigation = Navigation.Map(static viewport => viewport with { Free = [PhysicalAxis.Horizontal] });
            Seq<View> ruled = [
                new View.Flex(PhysicalAxis.Horizontal, Corner) { Sticks = PhysicalAxis.Vertical },
                new View.Flex(PhysicalAxis.Vertical, navigation.Map(viewport => (View)(viewport.Overview(Plane, Playhead.Map(Needle).ToSeq()) with {
                    Role = StyleRole.Lane,
                    Width = Sizing.Grow.Unit,
                })).ToSeq() + Seq<View>(Ruler(navigation)) + Previewing.ToSeq()) { Width = Sizing.Grow.Unit, Sticks = PhysicalAxis.Vertical },
            ];
            return new View.Scroll(PhysicalAxis.Vertical, new View.Grid(
                new Tracks([Sizing.Fit.Content, Sizing.Grow.Unit]),
                ruled.Cons(Row.Flatten(Lanes, static lane => lane.Children, static lane => lane.Key, static lane => !lane.Collapsed, static _ => true).Map(row => Seq<View>(Header(row), Track(row.Item, navigation))))) {
                Width = Sizing.Grow.Unit,
                Accessible = new Accessible { Role = AccessRole.Tree },
            }).Grown;
        }
    }

    private View.Plot Ruler(Option<Part.Viewport> navigation) {
        Seq<View> shade = Preview.Map(static span => (View)new View.Mark(new Figure.Region { First = span }) { Role = StyleRole.Selection }).ToSeq();
        return new View.Plot(Plane, Playhead.Match(
            Some: at => Scrubbed.Match(
                Some: scrubbed => Seq(new Handles<float>(at, Points.Scalar(Plane, Lens.identity<float>()), scrubbed).Drawn(Plane, shade)),
                None: () => shade.Add(Needle(at))),
            None: () => shade)) {
            Role = StyleRole.Lane,
            Width = Sizing.Grow.Unit,
            Guides = [new Guide(PhysicalAxis.Horizontal)],
            Part = navigation.Map(static viewport => (Part)viewport),
        };
    }

    private Option<View> Previewing
        => from span in Preview
           from previewed in Previewed
           from plane in Plane.WithDomain(PhysicalAxis.Horizontal, span)
           select (View)new View.Plot(Plane, [
               new Brush(plane, edit => previewed(edit.Choose(static held => held.Dimension(PhysicalAxis.Horizontal)).Map(static axis => axis.Domain).As())).Drawn(Plane),
        ]) {
               Role = StyleRole.Lane,
               Width = Sizing.Grow.Unit,
           };

    private View.Plot Track(Lane<TItem> lane, Option<Part.Viewport> navigation) {
        Seq<(HandlePoint Point, int Item, int Handle)> placed = Placed(lane.Items).Strict();
        Seq<View> under = Playhead.Map(Needle).ToSeq();
        return new View.Plot(Plane, lane.Locked
            ? under + placed.Filter(static held => held.Handle is 0).Map(held => Draw(held.Point, held.Item, held.Handle))
            : Seq(new Handles<Seq<TItem>>(lane.Items, new Points<Seq<TItem>>(items => Placed(items).Map(static held => held.Point), (items, targets, _) => Moved(items, targets)), edit => Edited(edit.Map(items => lane with { Items = items }).As())) {
                Selection = new Selection.Many(toHashSet(placed.Filter(held => held.Handle is 0 && Selection.Holds(Keyed(lane.Items[held.Item]))).Map(static held => held.Point.Key))),
                Selected = Some<Func<Edit<Selection>, IO<Unit>>>(edit => Selected(edit.Map(held => held.Renamed(toHashMap(placed.Map(point => (point.Point.Key, Some(Keyed(lane.Items[point.Item]))))))).As())),
                Marquee = Marquee.Box,
                Handle = (key, at) => Slot(key).Map(slot => Draw(new HandlePoint(key, at), slot.Item, slot.Handle)).IfNone(() => new View.Pin(at, new View.Box())),
            }.Drawn(Plane, under))) {
            Key = lane.Key,
            Role = StyleRole.Lane,
            Width = Sizing.Grow.Unit,
            Part = navigation.Map(static viewport => (Part)viewport),
            Accessible = new Accessible { Role = AccessRole.Group, Label = lane.Label },
        };

        View Draw(HandlePoint point, int item, int handle) => Faced(lane, lane.Items[item], point, handle is 0);

        Option<(HandlePoint Point, int Item, int Handle)> Slot(Key key) => Optional(key as Key.Ordinal).Filter(ordinal => ordinal.Index < (uint)placed.Count).Bind(ordinal => placed.At((int)ordinal.Index));

        (Seq<TItem> Value, HashMap<Key, Option<Key>> Renames) Moved(Seq<TItem> items, Seq<HandlePoint> targets) {
            ILookup<int, (int Handle, float To)> moves = targets.Choose(target => Slot(target.Key).Map(slot => (slot.Item, Move: (slot.Handle, To: target.At.X)))).ToLookup(static held => held.Item, static held => held.Move);
            return (items.Map((item, index) => moves.Contains(index) ? Timed.Set(Timed.Get(item).Moved(toSeq(moves[index])), item) : item), []);
        }
    }

    private View.Flex Header(Row<Lane<TItem>> row) {
        Lane<TItem> lane = row.Item;
        return new View.Flex(PhysicalAxis.Horizontal,
            row.Lead(Some(Edited(Edit.Of(EditPhase.Commit, lane with { Collapsed = !lane.Collapsed }))))
            + Seq<View>(new View.Text([lane.Label]) { Role = StyleRole.Label, MaxLines = 1, Width = Sizing.Grow.Unit, States = lane.Muted ? [StyleState.Disabled] : [] })
            + Toggles(lane)
            + Seq(Flag(StyleRole.Lock, lane.Locked, locked => lane with { Locked = locked }), Flag(StyleRole.Visibility, !lane.Muted, audible => lane with { Muted = !audible }))) {
            Role = StyleRole.Lane,
            Accessible = new Accessible { Role = AccessRole.TreeItem, Label = lane.Label, Expanded = row.Open },
        };
    }

    private View Flag(StyleRole glyph, bool on, Func<bool, Lane<TItem>> lane)
        => new Toggle(on, edit => Edited(edit.Map(lane).As())) {
            Content = [Toggle.Glyphed(glyph, Check.Of(on))],
            Kind = ToggleKind.Button,
        }.Drawn;

    private View.Pin Faced(Lane<TItem> lane, TItem item, HandlePoint point, bool lead) => lead ? Clipped(lane, item, point) : new View.Pin(point.At, new View.Box()) { Role = StyleRole.Grip, Align = UnitPoint.Center };

    private View.Pin Clipped(Lane<TItem> lane, TItem item, HandlePoint point) {
        Timing timing = Timed.Get(item);
        return new View.Pin(point.At, Face.Map(face => face(item)).IfNone(static () => new View.Box())) {
            Role = timing.Role,
            Span = timing.Switch(clip: static clip => Some(new Vector2(clip.Span.Span, (float)Fraction.MaxValue)), point: static _ => None),
            Align = UnitPoint.Center,
            States = toHashSet(Seq(Some(StyleState.Selected).Filter(_ => Selection.Holds(Keyed(item))), Some(StyleState.Disabled).Filter(_ => lane.Muted)).Somes()),
        };
    }

    // --- [HANDLES]

    private Seq<(HandlePoint Point, int Item, int Handle)> Placed(Seq<TItem> items)
        => items.Map((item, index) => Timed.Get(item).Switch<Seq<float>>(clip: static clip => [clip.Span.Mid, clip.Span.From, clip.Span.To], point: static point => [point.At])
                .Map((along, handle) => (At: new Vector2(along, (float)Fraction.Half), Item: index, Handle: handle))).Flatten()
            .Map(static (held, index) => (new HandlePoint(new Key.Ordinal((uint)index), held.At), held.Item, held.Handle));

    // --- [READS]

    private static View Needle(float at) => new View.Mark(new Figure.Path([new Vector2(at, (float)Fraction.MinValue), new Vector2(at, (float)Fraction.MaxValue)])) { Role = StyleRole.Needle };
}
