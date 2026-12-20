using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Input;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Mounting;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record OpenedView(LayoutNode Owner, View.Opening Opening) {
    internal Key Pane => new Key.Path(Owner.Path);
    internal Seq<Key> Anchor => Owner.Path;
    internal Seq<Act> Acts => Opening.Trigger.Acts;
    internal Option<NodaTime.Duration> Delay => Opening.Trigger.Hovered;
    internal bool Dismisses => Opening.Dismissed.IsSome || !Acts.IsEmpty;
    internal bool IsSubmenu => Opening.Tier == Tier.Menu && Owner.View.Spoken.Role == Some(AccessRole.MenuItem);

    internal bool Holds(Seq<Key> path) => path.Head == Some(Pane);

    internal bool Live(HitMap map) => map.Frame(Pane).IsSome || map.Tree(Anchor).Exists(tree => !map.Inert(tree.Pane));
}

internal sealed record Openings {

    // --- [STATE]

    internal static Openings Idle { get; } = new();

    private static readonly Snapshot<Unit> s_commands = new([unit], static (_, _) => unitIO);

    internal HashMap<Seq<Key>, Option<SKPoint>> Open { get; init; }
    internal HashSet<Seq<Key>> Hovered { get; init; }
    internal HashMap<Seq<Key>, Focus> Returns { get; init; }

    // --- [VIEWS]

    internal static Seq<OpenedView> Triggered(HitMap map)
        => map.Panes.Bind(static pane => pane.Tree.Layout.Bearing(NodeTrait.Opening)).Choose(static layout => layout.View switch {
            View.Opening opening => Some(new OpenedView(layout, opening)),
            { Behavior.Menu.IsEmpty: false } view => Some(new OpenedView(layout, new View.Opening(view,
                new Lazy<View>(() => new Controls.Commands.Menu<Unit>(view.Behavior.Menu.Map(static Row<Unit> (command) => command), s_commands))) {
                Trigger = new Trigger.Secondary(),
                Tier = Tier.Menu,
            })),
            View.Flex or View.Grid or View.List or View.Scroll or View.Layers or View.Fitted
                or View.Overflowing or View.Plotted or View.Mark or View.Text or View.Glyph or View.Image
                or View.Native or View.Component => None,
        }).Filter(held => held.Live(map)).Strict();

    internal Seq<OpenedView> Layers(HitMap map) => map.Triggers.Filter(held => Open.ContainsKey(held.Anchor));

    internal Seq<PaneContent> Panes(StageLayout layout)
        => from held in Layers(layout.Map)
           from owner in layout.Map.Staged(held.Anchor).ToSeq()
           where owner.IntersectsWith(layout.Stage.Detached(layout.Map.Region(held.Anchor)).IfNone(layout.Stage.Bounds))
           let previous = layout.Content(held.Pane).Filter(_ => held.Opening.Trigger is Trigger.Typed && layout.Map.Frame(held.Pane).IsSome)
           select previous.IfNone(() => new PaneContent(held.Pane, Open.Find(held.Anchor).Flatten().Match(
               Some: static _ => (Place)new Place.Pointer(),
               None: () => new Place.Beside(Some(held.Pane))),
               held.Opening.Tier, held.Opening.Opened.Value) {
               Entrance = Some<Entrance>(new Entrance.Grow(new Key.Path(held.Anchor))),
           });

    // --- [TRANSITIONS]

    internal (Openings Next, Seq<IO<Unit>> Dismissed) Toggled(Seq<OpenedView> shown, OpenedView held, Option<SKPoint> at) {
        Option<SKPoint> pointed = at.Filter(_ => held.Opening.Trigger.AtPointer);
        (Openings Next, Seq<IO<Unit>> Dismissed) others = Closed(shown.Filter(open => open.Dismisses && open.Anchor != held.Anchor && !open.Holds(held.Anchor)));
        return (Open.ContainsKey(held.Anchor), Hovered.Contains(held.Anchor), pointed.IsSome) switch {
            (true, true, false) => (others.Next with { Hovered = others.Next.Hovered.Remove(held.Anchor) }, others.Dismissed),
            (true, false, false) => Closed([held]),
            _ => (others.Next with {
                Open = others.Next.Open.AddOrUpdate(held.Anchor, pointed),
                Hovered = others.Next.Hovered.Remove(held.Anchor),
            }, others.Dismissed),
        };
    }

    internal (Openings Next, Seq<IO<Unit>> Dismissed) Closed(Seq<OpenedView> closing) {
        Seq<Seq<Key>> anchors = closing.Map(static held => held.Anchor).Strict();
        return (this with { Open = Open.RemoveRange(anchors), Hovered = Hovered.RemoveRange(anchors) },
            closing.Filter(held => Open.ContainsKey(held.Anchor)).Choose(static held => held.Opening.Dismissed));
    }

    internal Openings OpenedByHover(Seq<Seq<Key>> anchors)
        => anchors.Filter(path => !Open.ContainsKey(path))
            .Fold(this, static (held, path) => held with { Open = held.Open.TryAdd(path, None), Hovered = held.Hovered.TryAdd(path) });

    internal Openings Kept(HashMap<Seq<Key>, Option<SKPoint>> open)
        => this with { Open = open, Hovered = Hovered.Filter(open.ContainsKey) };

    internal static Option<OpenedView> Numbered(HitMap map, Option<Seq<Key>> focused, Option<Seq<Key>> hovered) {
        Seq<(OpenedView View, Option<Key> Scope)> entries = map.Triggers.Choose(static view =>
            view.Opening.Trigger is Trigger.Typed typed && !view.Owner.Style.Phase.Has(StyleState.Disabled)
                ? Some((view, typed.Scope)) : None).Strict();
        return Seq(focused, hovered).Somes().Choose(path => path.Inits.Rev().Choose(map.Node)
            .Filter(static node => !node.Style.Phase.Has(StyleState.Disabled))
            .Choose(node => entries.Find(entry => entry.View.Anchor == node.Path || (entry.View.Anchor.StartsWith(node.Path)
                && entry.Scope.Match(Some: scope => node.View.Key == Some(scope),
                    None: () => node.View.Spoken.Role == Some(AccessRole.Slider))))
                .Map(static entry => entry.View)).Head).Head;
    }

    internal Openings Typed(HitMap map, Seq<Key> focus)
        => map.Triggers.Filter(held => held.Opening.Trigger is Trigger.Typed && focus.StartsWith(held.Anchor))
            .Fold(this, static (held, view) => held with { Open = held.Open.TryAdd(view.Anchor, None), Hovered = held.Hovered.Remove(view.Anchor) });

    internal Seq<OpenedView> Picked(HitMap map, Seq<Key> owner)
        => Layers(map).Filter(held => held.Holds(owner) && owner.Inits.Exists(prefix =>
            map.Node(prefix).Exists(static layout => layout.View.Spoken.Role.Exists(static role => role.Picks))));

    // --- [TIMING]

    internal bool Over(HitMap map, OpenedView held, Option<(Key Pane, SKPoint At)> pointer)
        => pointer.Exists(at => Contains(map, held.Anchor, at) || (Open.ContainsKey(held.Anchor) && map.Frame(held.Pane).Exists(frame => frame.Pane == at.Pane)));

    internal HashMap<Seq<Key>, NodaTime.Duration> Pending(HitMap map, Option<(Key Pane, SKPoint At)> pointer)
        => toHashMap(map.Triggers.Filter(held => !Open.ContainsKey(held.Anchor) && Over(map, held, pointer)).Choose(static held => held.Delay.Map(delay => (held.Anchor, delay))));

    private static bool Contains(HitMap map, Seq<Key> path, (Key Pane, SKPoint At) at)
        => path.Head.Bind(map.Presented).Exists(tree => tree.Pane == at.Pane && tree.Visible(path).Exists(shown => shown.Contains(at.At)));
}
