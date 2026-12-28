using System.ComponentModel;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Panels;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Layout;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record OpenedView(LayoutNode Owner, View.Opening Opening) {
    [Description("What the view is kept open under. A view that opens a list and has a menu holds both, each under its own")]
    internal Seq<Key> Identity { get; init; } = Owner.Path;
    internal Key Pane => new Key.Path(Identity);
    internal Seq<Key> Anchor => Owner.Path;
    internal Seq<InputAction> Acts => Opening.Trigger.Acts;
    internal Option<NodaTime.Duration> Delay => Opening.Trigger.Hovered;
    internal bool Dismisses => Opening.Dismissed.IsSome || !Acts.IsEmpty;
    internal bool IsSubmenu => Opening.Tier == Tier.Menu && Owner.View.Accessibility.Role == Some(AccessibilityRole.MenuItem);

    internal bool Holds(Seq<Key> path) => path.Head == Some(Pane);

    internal bool Live(HitMap map) => map.Frame(Pane).IsSome || map.Tree(Anchor).Exists(tree => !map.Inert(tree.Pane));
}

internal sealed record Completion(Seq<Key> Anchor, View.Opening Opening, string Text, Option<View> Matches) {
    internal bool Holds(Seq<Key> path) => path.Head == Some<Key>(new Key.Path(Anchor));
}

internal sealed record Openings {
    internal static Openings Idle { get; } = new();

    internal HashMap<Seq<Key>, Option<SKPoint>> Open { get; init; }
    internal HashSet<Seq<Key>> Hovered { get; init; }
    internal HashMap<Seq<Key>, Focus> Returns { get; init; }
    internal Option<Completion> Completing { get; init; }

    // --- [VIEWS]

    internal static Seq<OpenedView> Triggered(HitMap map)
        => map.Panes.Bind(static pane => pane.Tree.Layout.Bearing(NodeTrait.Opening)).Bind(static layout =>
            layout.View.Case<View.Opening>().Map(opening => new OpenedView(layout, opening)).ToSeq()
            + Some(layout.View).Filter(static view => !view.Behavior.Menu.IsEmpty).Map(view => new OpenedView(layout,
                new View.Opening(view, () => new Menu<Unit>(view.Behavior.Menu.Map(static Row<Unit> (command) => command), CommandState.Stateless)) {
                    Trigger = new Trigger.Secondary(),
                    Tier = Tier.Menu,
                }) {
                Identity = view is View.Opening ? layout.Path.Add(Slots.Menu) : layout.Path,
            }).ToSeq()).Filter(held => held.Live(map)).Strict();

    internal Seq<OpenedView> Layers(HitMap map) => map.Triggers.Filter(held => Open.ContainsKey(held.Identity));

    internal Seq<PaneContent> Panes(StageLayout layout)
        => from held in Layers(layout.Map)
           from owner in layout.Map.Staged(held.Anchor).ToSeq()
           where owner.IntersectsWith(layout.Stage.Detached(layout.Map.Region(held.Anchor)).IfNone(layout.Stage.Bounds))
           let matches = Completing.Filter(completion => completion.Anchor == held.Identity).Bind(static completion => completion.Matches)
           let previous = layout.Content(held.Pane).Filter(_ => held.Opening.Trigger is Trigger.Typed && layout.Map.Frame(held.Pane).IsSome)
           select previous.IfNone(() => new PaneContent(held.Pane, Open.Find(held.Identity).Flatten().Match(
               Some: static _ => (Place)new Place.Pointer(),
               None: () => new Place.Beside(Some<Key>(new Key.Path(held.Anchor)))),
               held.Opening.Tier, matches.IfNone(() => held.Opening.Opened.Value)) {
               Entrance = Some<Entrance>(new Entrance.Grow(new Key.Path(held.Anchor))),
               Layout = held.Anchor.Head.Bind(pane => layout.Content(pane)).Bind(static owner => owner.Layout),
           });

    internal static Option<OpenedView> Numbered(HitMap map, Option<Seq<Key>> focused, Option<Seq<Key>> hovered) {
        Seq<(OpenedView View, Option<Key> Scope)> entries = map.Triggers.Choose(static view =>
            view.Opening.Trigger is Trigger.Typed typed && !view.Owner.Style.Phase.Has(StyleState.Disabled)
                ? Some((view, typed.Scope)) : None).Strict();
        return Seq(focused, hovered).Somes().Choose(path => path.Inits.Rev().Choose(map.Node)
            .Filter(static node => !node.Style.Phase.Has(StyleState.Disabled))
            .Choose(node => entries.Find(entry => entry.View.Anchor == node.Path || (entry.View.Anchor.StartsWith(node.Path)
                && entry.Scope.Match(Some: scope => node.View.Key == Some(scope),
                    None: () => node.View.Accessibility.Role == Some(AccessibilityRole.Slider))))
                .Map(static entry => entry.View)).Head).Head;
    }

    internal Seq<OpenedView> Picked(HitMap map, Seq<Key> owner)
        => Layers(map).Filter(held => held.Holds(owner) && (map.InteractionAt(owner).Exists(static target => target.Interaction is Interaction.Choose { Picks: true }) || owner.Inits.Exists(prefix =>
            map.Node(prefix).Exists(static layout => layout.View.Accessibility.Role.Exists(static role => role.Picks)))));

    // --- [TRANSITIONS]

    internal (Openings Next, Seq<IO<Unit>> Dismissed) Toggled(HitMap map, OpenedView held, Option<SKPoint> at) {
        Option<SKPoint> pointed = at.Filter(_ => held.Opening.Trigger.AtPointer);
        (Openings Next, Seq<IO<Unit>> Dismissed) others = Closed(map, Layers(map).Filter(open => open.Dismisses && open.Identity != held.Identity && !open.Holds(held.Anchor)));
        return (Open.ContainsKey(held.Identity), Hovered.Contains(held.Identity), pointed.IsSome) switch {
            (true, true, false) => (others.Next with { Hovered = others.Next.Hovered.Remove(held.Identity) }, others.Dismissed),
            (true, false, false) => Closed(map, [held]),
            _ => (others.Next with {
                Open = others.Next.Open.AddOrUpdate(held.Identity, pointed),
                Hovered = others.Next.Hovered.Remove(held.Identity),
            }, others.Dismissed),
        };
    }

    internal (Openings Next, Seq<IO<Unit>> Dismissed) Closed(HitMap map, Seq<OpenedView> closing, Seq<Key> settled = default) {
        Seq<Seq<Key>> closed = closing.Map(static held => held.Identity).Strict();
        return (this with { Open = Open.RemoveRange(closed), Hovered = Hovered.RemoveRange(closed) },
            closing.Filter(held => Open.ContainsKey(held.Identity)).Bind(held => map.Tree([held.Pane]).ToSeq()
                .Bind(tree => tree.Watching.Filter(node => node.Path != settled).Choose(static node => node.View.Behavior.Interaction.Bind(static part => part.Withdrawn)))
                + held.Opening.Dismissed.ToSeq()));
    }

    internal Openings OpenedByHover(Seq<Seq<Key>> hovered)
        => hovered.Filter(path => !Open.ContainsKey(path))
            .Fold(this, static (held, path) => held with { Open = held.Open.TryAdd(path, None), Hovered = held.Hovered.TryAdd(path) });

    internal Openings Typing(HitMap map, Option<TextSession> session, Openings before, Option<TextSession> was) {
        Option<Completion> next = session.Bind(typed => Completed(map, typed));
        bool retyped = session.Exists(typed => typed.Retyped(was));
        return Kept(next.Match(
            Some: completion => (completion.Matches.IsSome, retyped) switch {
                (false, _) => Open.Remove(completion.Anchor),
                (true, true) => Open.TryAdd(completion.Anchor, None),
                (true, false) => Open,
            },
            None: () => before.Completing.Filter(ended => before.Open.ContainsKey(ended.Anchor)).Map(ended => Open.Remove(ended.Anchor)).IfNone(Open)))
            with { Completing = next };
    }

    internal Option<OpenedView> Listing(HitMap map)
        => Completing.Bind(completion => Layers(map).Find(view => view.Identity == completion.Anchor));

    private Option<Completion> Completed(HitMap map, TextSession session)
        => from field in Optional(session.Field as Key.Path)
           from view in map.Triggers.Find(held => held.Opening.Matching.IsSome && field.Segments.StartsWith(new Key.Path(held.Anchor).Segments))
           from match in view.Opening.Matching
           select Completing.Filter(held => ReferenceEquals(held.Opening, view.Opening) && string.Equals(held.Text, session.Selection.Text, StringComparison.Ordinal))
               .IfNone(() => new Completion(view.Anchor, view.Opening, session.Selection.Text, match(session.Selection.Text)));

    internal Openings Kept(HashMap<Seq<Key>, Option<SKPoint>> open)
        => this with { Open = open, Hovered = Hovered.Filter(open.ContainsKey) };

    // --- [TIMING]

    internal bool Over(HitMap map, OpenedView held, Option<(Key Pane, SKPoint At)> pointer)
        => pointer.Exists(at => Contains(map, held.Anchor, at) || (Open.ContainsKey(held.Identity) && map.Frame(held.Pane).Exists(frame => frame.Pane == at.Pane)));

    internal HashMap<Seq<Key>, NodaTime.Duration> Pending(HitMap map, Option<(Key Pane, SKPoint At)> pointer)
        => toHashMap(map.Triggers.Filter(held => !Open.ContainsKey(held.Identity) && Over(map, held, pointer)).Choose(static held => held.Delay.Map(delay => (held.Identity, delay))));

    private static bool Contains(HitMap map, Seq<Key> path, (Key Pane, SKPoint At) at)
        => path.Head.Bind(map.Presented).Exists(tree => tree.Pane == at.Pane && tree.Visible(path).Exists(shown => shown.Contains(at.At)));
}
