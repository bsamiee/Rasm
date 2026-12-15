using Rasm.UI.Editing;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rasm.UI.Styling;
using SkiaSharp;
using SuperLinq;
using Topten.RichTextKit.Utils;

namespace Rasm.UI.Accessibility;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record AccessibilityNode(Key Key, AccessRole Role, Accessible Spoken, Seq<Act> Actions, Phase Phase, SKRect Frame, Seq<AccessibilityNode> Children) {
    internal Seq<Key> Path { get; init; }
}

public sealed record AccessibilityTree(Seq<AccessibilityNode> Roots) {
    public static AccessibilityTree Empty { get; } = new(Seq<AccessibilityNode>());

    public Seq<AccessibilityNode> Flattened => Roots.Bind(static root => toSeq(SuperEnumerable.TraverseDepthFirst(root, static node => node.Children)));

    public Option<AccessibilityNode> Find(Key key) => Flattened.Find(node => node.Key == key);

    // --- [PROJECTION]

    internal static AccessibilityTree Of(HitMap map, PaneTree tree, HashSet<Seq<Key>> open)
        => map.Inert(tree.Pane) switch {
            true => Empty,
            false => new(Projected(map, tree, open, [tree.Layout], None, Accessible.Derived, Trampoline.Pure).Run()),
        };

    internal static bool Presents(HitMap map, Seq<Key> path)
        => map.Tree(path).Exists(tree => !map.Inert(tree.Pane) && tree.Frame(path).IsSome && tree.Index.Find(path).Match(
            Some: layout => Labeled(tree, layout, tree.Owned(path), []).Role.IsSome,
            None: () => map.PartAt(path).IsSome));

    private static Trampoline<Seq<AccessibilityNode>> Projected(HitMap map, PaneTree tree, HashSet<Seq<Key>> open, Seq<LayoutNode> layouts,
        Option<(PartOwner Owner, HashSet<Seq<Key>> Offers)> owner, Accessible inherited, Func<Seq<AccessibilityNode>, Trampoline<Seq<AccessibilityNode>>> next)
        => layouts.AsEnumerable().AggregateRight(next, (layout, remaining) => nodes => Trampoline.More(() =>
            Described(map, tree, open, layout, map.PartAt(layout.Path).Map(static held => (Owner: held, Offers: held.Part.Offers(held.Layout))) || owner, inherited,
                described => remaining(nodes + described))))([]);

    private static Trampoline<Seq<AccessibilityNode>> Described(HitMap map, PaneTree tree, HashSet<Seq<Key>> open, LayoutNode layout, Option<(PartOwner Owner, HashSet<Seq<Key>> Offers)> owning,
        Accessible inherited, Func<Seq<AccessibilityNode>, Trampoline<Seq<AccessibilityNode>>> complete) {
        Accessible accessible = Labeled(tree, layout, owning.IsSome, open);
        Accessible passed = accessible.Role.Match(
            Some: static _ => Accessible.Derived,
            None: () => (Accessible.Derived with { Label = accessible.Label, Help = accessible.Help, Shortcut = accessible.Shortcut }).Combine(inherited));
        return Projected(map, tree, open, layout.Children, owning, passed, nested => {
            Seq<AccessibilityNode> children = (nested + Spanned(map, tree, layout)).Strict();
            return Trampoline.More(() => complete((from role in accessible.Role
                                                   from frame in tree.Frame(layout.Path)
                                                   select Seq(new AccessibilityNode(
                                                       Keyed(layout),
                                                       role,
                                                       accessible.Combine(Accessible.Derived with { Label = role.NamedByContents ? Accessible.Joined(Texts(layout)) : None }).Combine(inherited),
                                                       toSeq((owning.Filter(held => held.Offers.Contains(layout.Path)).Map(held => Offered(tree, held.Owner, layout.Path)).IfNone([]) + Triggers(layout)).Distinct()),
                                                       layout.Style.Phase,
                                                       frame,
                                                       children) { Path = layout.Path })).IfNone(children)));
        });
    }

    private static Accessible Labeled(PaneTree tree, LayoutNode layout, bool owned, HashSet<Seq<Key>> open) {
        Accessible anchored = layout.View switch {
            View.Opening opening => opening.Trigger.AnchorRole.Map(role => Accessible.Derived with { Role = role, Expanded = open.Contains(layout.Path) }).IfNone(Accessible.Derived),
            View => Accessible.Derived,
        };
        Accessible root = (layout.Path == tree.Layout.Path, tree.Tier) switch {
            (true, var tier) when tier == Tier.Modal => Accessible.Derived with { Role = AccessRole.Dialog },
            (true, var tier) when tier == Tier.Tag => Accessible.Derived with { Role = AccessRole.Tooltip },
            (true, var tier) when tier == Tier.Menu => Accessible.Derived with { Role = AccessRole.Popover },
            _ => Accessible.Derived,
        };
        Accessible derived = (owned, layout.View.Behavior.Link.IsSome) switch {
            (true, _) => Accessible.Derived,
            (false, true) => Accessible.Derived with { Role = AccessRole.Link },
            (false, false) => layout.View switch {
                View.Scroll => tree.ScrollerAt(layout.Path).Map(static scroller => Accessible.Derived with {
                    Role = AccessRole.ScrollArea,
                    Value = Some(scroller.Overflow.Max).Filter(static extent => extent > 0f).Map<AccessValue>(extent => new AccessValue.Ranged(scroller.Value, 0f, extent)),
                    Orientation = scroller.Axis,
                }).IfNone(Accessible.Derived),
                View.Text text => Accessible.Derived with { Role = AccessRole.Text, Label = text.Content },
                View.Glyph or View.Image => Pictured(layout.View),
                View => Accessible.Derived,
            },
        };
        Accessible described = layout.View.Spoken.Combine(anchored).Combine(root).Combine(derived);
        return (from chart in described.Chart
                from frame in layout.Plotted(SKPoint.Empty)
                let spacing = layout.Within(StyleRole.Tick)[StyleLength.Spacing]
                select described with {
                    Chart = chart with {
                        Axes = chart.Axes.Map(axis => frame.Plane.Dimensions.Find(held => held.Axis == axis.Axis)
                            .Map(held => axis with { Gridlines = held.Axis.Ticks(spacing / frame.Pixels(held.Along)).Filter(static tick => tick.Major).Map(static tick => tick.Value) })
                            .IfNone(axis)),
                    },
                }).IfNone(described);
    }

    private static Key Keyed(LayoutNode layout)
        => layout.View switch {
            View.Native native => native.Control,
            View => new Key.Path(layout.Path),
        };

    private static Seq<Act> Triggers(LayoutNode layout)
        => layout.View switch {
            View.Opening opening => opening.Trigger.Acts,
            { Behavior.Menu.IsEmpty: false } => [Act.ShowMenu],
            View => [],
        };

    private static Seq<AccessibilityNode> Spanned(HitMap map, PaneTree tree, LayoutNode layout)
        => layout.TextNode.Map(text => toSeq(text.Typeset.Parts.AsIterable()).Choose(laid =>
            from owner in map.PartAt(layout.Path.Add(new Key.Ordinal((uint)laid.Key)))
            let span = text.Written.Spans[laid.Key]
            let role = span.Role.Exists(static held => held.Is(StyleRole.Link)) ? AccessRole.Link : AccessRole.Button
            select new AccessibilityNode(new Key.Path(owner.Path), role, Accessible.Derived with { Role = role, Label = string.Concat(laid.Value.Map(static run => Utf32Utils.FromUtf32(run.Text))).Trim() },
                Offered(tree, owner, owner.Path), Phase.Of(layout.Style.Phase.Marks.Add(layout.Style.Phase.Tone).Union(span.States)), owner.Bounds, []) { Path = owner.Path })).IfNone([]);

    private static Accessible Pictured(View node) => node.Spoken.Label.Map(static _ => Accessible.Derived with { Role = AccessRole.Image }).IfNone(Accessible.Derived);

    private static Seq<string> Texts(LayoutNode layout)
        => toSeq(SuperEnumerable.TraverseDepthFirst(layout, static node => node.Children)).Choose(static node => node.TextNode.Map(static text => text.Written.Content));

    // --- [ACTIONS]

    private static Seq<Act> Offered(PaneTree tree, PartOwner owner, Seq<Key> path)
        => toSeq(Act.Items).Filter(act => act.Offered && owner.Part.Performed(new Gesture.Perform(act), new HitTarget(tree, owner, path)).IsSome);
}
