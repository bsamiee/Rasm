using System.Globalization;
using System.Runtime.CompilerServices;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Accessibility;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record AccessibilityNode(Key Key, AccessRole Role, Accessible Spoken, Seq<Act> Actions, Phase Phase, SKRect Frame, Seq<AccessibilityNode> Children) {
    internal Seq<Key> Path { get; init; }
    internal Option<SKRect> Clip { get; init; }

    public Option<SKRect> VisibleFrame => Some(Clip.Map(clip => SKRect.Intersect(Frame, clip)).IfNone(Frame)).Filter(static frame => !frame.IsEmpty);

    public Option<string> Accelerator => Spoken.Shortcut.Map(static shortcut => shortcut.Spelled);

    public bool Secret(Option<TextSession> entering) => entering.Exists(session => session.Rules.Secret && session.Field == Key);

    public Option<AccessValue> Value(Option<TextSession> entering) => Spoken.Value.Filter(_ => !Secret(entering));
}

public sealed record AccessibilityTree(Seq<AccessibilityNode> Roots, QuantityFormat Format) {
    private static readonly ConditionalWeakTable<AccessibilityTree, Index> s_indexes = [];

    public static AccessibilityTree Empty { get; } = new([], new QuantityFormat(CultureInfo.InvariantCulture));

    public Seq<AccessibilityNode> Flattened => Indexed.Nodes;

    public Option<AccessibilityNode> Find(Key key) => Indexed.ByKey.Value.Find(key);

    public HashMap<Key, AccessibilityNode> Parents => Indexed.Parents.Value;

    private Index Indexed => s_indexes.GetValue(this, static tree => new Index(tree.Roots));

    private sealed class Index(Seq<AccessibilityNode> roots) {
        internal Seq<AccessibilityNode> Nodes { get; } = roots.Bind(static root => toSeq(SuperEnumerable.TraverseDepthFirst(root, static node => node.Children))).Strict();

        internal Lazy<HashMap<Key, AccessibilityNode>> ByKey => field ??= new(() =>
            toHashMap(Nodes.DistinctBy(static node => node.Key).Select(static node => (node.Key, node))));

        internal Lazy<HashMap<Key, AccessibilityNode>> Parents => field ??= new(() =>
            toHashMap(Nodes.Bind(static node => node.Children.Map(child => (child.Key, node)))));
    }

    // --- [PROJECTION]

    internal static AccessibilityTree Of(HitMap map, PaneTree tree, HashSet<Seq<Key>> open)
        => map.Inert(tree.Pane) switch {
            true => Empty with { Format = tree.Layout.Cascade.Theme.Host.Format },
            false => new(new Projection(map, tree, open).Projected([tree.Layout], None, absorbed: false, Accessible.Derived).Run(), tree.Layout.Cascade.Theme.Host.Format),
        };

}

[SmartEnum]
public sealed partial class ElementChange {
    private static readonly Seq<StyleState> s_states = toSeq(Check.Items).Choose(static check => check.State).Add(StyleState.Disabled).Strict();

    public static readonly ElementChange Value = new(static (prior, next) =>
        prior.Spoken.Value != next.Spoken.Value
        || prior.Spoken.Expanded != next.Spoken.Expanded
        || s_states.Exists(state => prior.Phase.Has(state) != next.Phase.Has(state)));
    public static readonly ElementChange Selection = new(static (prior, next) => Selected(prior) != Selected(next));

    [UseDelegateFromConstructor]
    internal partial bool Differs(AccessibilityNode prior, AccessibilityNode next);

    private static HashSet<Key> Selected(AccessibilityNode node) => toHashSet(node.Children.Filter(static child => child.Phase.Has(StyleState.Chosen)).Map(static child => child.Key));
}

[SmartEnum]
public sealed partial class DetentKind {
    public static readonly DetentKind Alignment = new();
    public static readonly DetentKind Limit = new();
}

public closed record AccessibilityNotice {
    public sealed record Announced(Key Element, string Text, AccessLive Live) : AccessibilityNotice;

    public sealed record Changed(Key Element, ElementChange Change) : AccessibilityNotice;

    public sealed record FocusChanged(Key Element) : AccessibilityNotice;

    public sealed record LayoutChanged(Key Element) : AccessibilityNotice;

    public sealed record Detent(Key Element, DetentKind Kind) : AccessibilityNotice;

    internal static Seq<AccessibilityNotice> Between(Key pane, AccessibilityTree was, AccessibilityTree now, QuantityFormat format) {
        if (ReferenceEquals(was, now)) return [];
        Seq<(Option<AccessibilityNode> From, AccessibilityNode To)> shown = now.Flattened.Map(node => (From: was.Find(node.Key), To: node)).Strict();
        bool rearranged = was.Flattened.Count != shown.Count || was.Roots.Map(static node => node.Key) != now.Roots.Map(static node => node.Key)
            || shown.Exists(static pair => pair.From.Match(Some: before => before.Frame != pair.To.Frame || before.VisibleFrame != pair.To.VisibleFrame || before.Role != pair.To.Role
                || before.Children.Map(static node => node.Key) != pair.To.Children.Map(static node => node.Key), None: static () => true));
        return (from pair in shown
                from before in pair.From.ToSeq()
                from change in toSeq(ElementChange.Items)
                where change.Differs(before, pair.To)
                select (AccessibilityNotice)new Changed(pair.To.Key, change))
            + rearranged switch {
                true => Seq<AccessibilityNotice>(new LayoutChanged(pane)),
                false => [],
            }
            + shown
                .Filter(static pair => pair.To.Spoken.Live.Announces && pair.From.ForAll(before =>
                    before.Spoken.Label != pair.To.Spoken.Label || before.Spoken.Value != pair.To.Spoken.Value))
                .Choose(pair => pair.To.Spoken.Spoken(format).Map(text => (AccessibilityNotice)new Announced(pair.To.Key, text, pair.To.Spoken.Live)));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file sealed record Projection(HitMap Hits, PaneTree Tree, HashSet<Seq<Key>> Open) {
    private static readonly Seq<Act> s_offered = toSeq(Act.Items).Filter(static act => act.Offered).Strict();
    private static readonly Seq<Act> s_directions = toSeq(Act.Items).Filter(static act => act.Toward.IsSome).Strict();

    private sealed record Captions(HashMap<Key, Seq<Seq<Key>>> Paths, HashSet<Seq<Key>> Referenced);

    private Captions Labels => field ??= CaptionsIn(Tree.Layout);

    private static Captions CaptionsIn(LayoutNode root) {
        Seq<LayoutNode> visible = Visible(root).Strict();
        Seq<(Seq<Key> Source, Key Label)> sources = visible.Choose(static node => node.View.Spoken.LabelledBy.Map(label => (node.Path, label))).Strict();
        if (sources.IsEmpty) return new([], []);
        HashSet<Key> wanted = toHashSet(sources.Map(static held => held.Label));
        bool qualified = wanted.Exists(static key => key is Key.Path);
        HashMap<Key, Seq<Seq<Key>>> paths = toHashMap((from node in visible
                                                       let local = node.Path.Last
                                                       from key in local.ToSeq() + (qualified ? Some<Key>(new Key.Path(node.Path)).Filter(path => local != Some(path)).ToSeq() : [])
                                                       where wanted.Contains(key)
                                                       select (Key: key, node.Path)).GroupBy(static held => held.Key, static held => held.Path)
            .Select(static group => (group.Key, toSeq(group).Strict())));
        return new(paths, toHashSet(sources.Choose(held => Caption(paths, held.Source, held.Label).Filter(path => path != held.Source))));
    }

    private static Option<Seq<Key>> Caption(HashMap<Key, Seq<Seq<Key>>> paths, Seq<Key> source, Key label)
        => paths.Find(label).Bind(matches => matches.Find(path => path.Last != Some(label))
            || Some(matches.AsEnumerable().MaxBy(path => source.AsSpan().CommonPrefixLength(path.AsSpan()))));

    private static Seq<LayoutNode> Visible(LayoutNode root)
        => root.Visible ? toSeq(SuperEnumerable.TraverseDepthFirst(root, static node => node.Children.Filter(static child => child.Visible))) : [];

    internal Trampoline<Seq<AccessibilityNode>> Projected(Seq<LayoutNode> layouts, Option<(PartOwner Owner, HashSet<Seq<Key>> Offers)> owner,
        bool absorbed, Accessible inherited, HashSet<string> superseded = default, Seq<AccessibilityNode> projected = default)
        => Trampoline.More(() => layouts.Head.Match(
            Some: layout => !layout.Visible
                ? Projected(layouts.Tail, owner, absorbed, inherited, superseded, projected)
                : Described(layout, owner, absorbed, inherited, superseded)
                    .Bind(described => Projected(layouts.Tail, owner, absorbed, inherited, superseded, projected + described)),
            None: () => Trampoline.Pure(projected)));

    private (Key Key, Accessible Spoken, Seq<Act> Acts) Labeled(LayoutNode layout, bool absorbed) {
        Key path = new Key.Path(layout.Path);
        bool plain = !absorbed && layout.View.Behavior.Link.IsNone;
        Accessible linked = layout.View.Behavior.Link.Filter(_ => !absorbed).Map(static _ => Accessible.Derived with { Role = AccessRole.Link }).IfNone(Accessible.Derived);
        (Key Key, Accessible Shown, Seq<Act> Acts) viewed = layout.View switch {
            View.Opening { Trigger: var trigger } => (path, trigger.AnchorRole
                .Map(role => Accessible.Derived with { Role = role, Expanded = Open.Contains(layout.Path) }).IfNone(linked), trigger.Acts),
            View.Native { Control: var control } => (control, linked, []),
            View.Scroll when plain => Tree.ScrollerAt(layout.Path).Map(scroller => (path, Accessible.Derived with {
                Role = AccessRole.ScrollArea,
                Value = Some(scroller.Overflow.Max).Filter(static extent => extent > 0f).Map<AccessValue>(extent => new AccessValue.Ranged(scroller.Value, 0f, extent)),
                Orientation = scroller.Axis,
            }, s_directions.Filter(act => act.Toward.Bind(scroller.Navigated)
                .Exists(value => scroller.Overflow.Clamped(value) != scroller.Value)))).IfNone((path, Accessible.Derived, [])),
            View.Text { Content: var content } when plain && !Masked(layout)
                => (path, !Labels.Referenced.IsEmpty && layout.Path.Inits.Exists(Labels.Referenced.Contains)
                    ? Accessible.Derived with { Role = AccessRole.Text, Value = Some<AccessValue>(new AccessValue.Text(content)) }
                    : Accessible.Derived with { Role = AccessRole.Text, Label = content }, []),
            View.Plotted { Crosshair.IsSome: true } when plain && layout.Preorder.Exists(static mark => mark.View.Key.IsSome && mark.View.Inspectable.IsSome)
                => (path, Accessible.Derived with { Role = AccessRole.Image },
                    s_directions.Filter(act => act.Toward.Exists(bearing => layout.Preorder.Exists(mark =>
                        mark.View.Key.IsSome && mark.View.Inspectable.Exists(figure => figure.Walks(bearing.Along)))))),
            View.Glyph or View.Image when plain => (path, layout.View.Spoken.Label
                .Map(static _ => Accessible.Derived with { Role = AccessRole.Image }).IfNone(Accessible.Derived), []),
            View.Flex or View.Grid or View.List or View.Scroll or View.Layers or View.Fitted or View.Overflowing or View.Plotted
                or View.Mark or View.Text or View.Glyph or View.Image or View.Component => (path, linked, []),
        };
        Accessible described = layout.View.Spoken
            .Combine(Accessible.Derived with {
                Role = layout.Path == Tree.Layout.Path
                    ? Tree.Tier.Map<Option<AccessRole>>(panel: None, card: None, strip: None,
                        tag: AccessRole.Tooltip, menu: AccessRole.Popover, modal: AccessRole.Dialog, body: None)
                    : None,
            })
            .Combine(viewed.Shown);
        return (
            viewed.Key,
            (from chart in described.Chart
             from frame in layout.Plotted(SKPoint.Empty)
             let grids = (from member in layout.Children
                          where member.Path.Last == Some(Key.Slot.Grid)
                          from mark in member.Children
                          from grid in mark.View.Traced.Bind(static figure => figure is Figure.Grid { Major: true } held ? Some(held) : None).ToSeq()
                          select grid).Strict()
             select described with {
                 Chart = chart with {
                     Axes = chart.Axes.Map(axis => {
                         Option<PhysicalAxis> along = axis.Along || frame.Plane.Dimensions.Find(held => held.Axis == axis.Axis).Map(static held => held.Along);
                         return axis with {
                             Gridlines = grids.Filter(grid => along == Some(grid.Along)).Bind(static grid => grid.Ticks.IfNone([]))
                                 .Filter(static tick => tick.Major).Map(static tick => tick.Value).Distinct().Strict(),
                         };
                     }),
                 },
             }).IfNone(described),
            layout.View.Behavior.Menu.IsEmpty ? viewed.Acts : viewed.Acts.Add(Act.ShowMenu));
    }

    private static bool Masked(LayoutNode layout, Option<int> part = default)
        => layout is LayoutNode.Text text && text.Typeset.Paragraph.Passage.Faces
            .Exists(face => face.Style.ReplacementCharacter is not '\0' && (part.IsNone || face.Style.Part == part));

    private static Option<string> Contents(LayoutNode layout)
        => Accessible.Joined(Visible(layout).Choose(static node => node.TextNode.Filter(static text => !Masked(text)).Map(static text => text.Written.Content)));

    private Trampoline<Seq<AccessibilityNode>> Described(LayoutNode layout, Option<(PartOwner Owner, HashSet<Seq<Key>> Offers)> owner,
        bool absorbed, Accessible inherited, HashSet<string> superseded) {
        Option<(PartOwner Owner, HashSet<Seq<Key>> Offers)> here = Hits.PartAt(layout.Path).Map(static held => (Owner: held, Offers: held.Part.Offers(held.Layout)));
        Option<(PartOwner Owner, HashSet<Seq<Key>> Offers)> owning = here || owner;
        (Key key, Accessible accessible, Seq<Act> acts) = Labeled(layout, absorbed || here.IsSome);
        Option<PartOwner> control = owning.Filter(held => held.Offers.Contains(layout.Path)).Map(static held => held.Owner);
        Option<(Key Key, Option<string> Text)> caption = (accessible.LabelledBy || inherited.LabelledBy)
            .Bind(label => Caption(Labels.Paths, layout.Path, label)).Filter(path => path != layout.Path).Bind(Tree.Index.Find)
            .Map(static held => (Key: (Key)new Key.Path(held.Path), Text: Contents(held)));
        Option<string> replacement = caption.Bind(static held => held.Text);
        HashSet<string> replaced = (accessible.Label || inherited.Label)
            .Filter(label => replacement.Exists(text => !string.Equals(text, label, StringComparison.Ordinal)))
            .Map(superseded.TryAdd).IfNone(superseded);
        bool covered = here.IsSome || accessible.Role.Map(static role => role.NamedByContents).IfNone(absorbed);
        return from nested in Projected(layout.Children, owning, covered, accessible.Role
                   .Map(static _ => Accessible.Derived)
                   .IfNone(() => (Accessible.Derived with {
                       Label = accessible.Label,
                       Help = accessible.Help,
                       Shortcut = accessible.Shortcut,
                       LabelledBy = accessible.LabelledBy,
                   }).Combine(inherited)), replaced)
               let children = (nested + layout.TextNode.Map(text => toSeq(text.Typeset.Parts.Keys).Choose(head =>
                   from owner in Hits.PartAt(layout.Path.Add(new Key.Position((uint)head)))
                   let span = text.Written.Spans[head]
                   let role = span.Role.Exists(static held => held.Is(StyleRole.Link)) ? AccessRole.Link : AccessRole.Button
                   let label = Masked(text, head) ? None
                       : Some(string.Concat(text.Written.Spans.Skip(head).TakeWhile(held => held.Part == span.Part).Map(static held => held.Text)).Trim())
                   select new AccessibilityNode(
                       new Key.Path(owner.Path),
                       role,
                       Accessible.Derived with { Role = role, Label = label },
                       Offered(owner, owner.Path),
                       Phase.Of(layout.Style.Phase.Marks.Add(layout.Style.Phase.Tone).Union(span.States)),
                       owner.Bounds,
                       []) { Path = owner.Path, Clip = Some(Tree.Visible(owner.Path).IfNone(SKRect.Empty)) })).IfNone([])).Strict()
               select (from role in accessible.Role
                       from frame in Tree.Frame(layout.Path)
                       let named = accessible
                           .Combine(Accessible.Derived with { Label = role.NamedByContents && !(role == AccessRole.Text && accessible.Value.IsSome) ? Contents(layout) : None })
                           .Combine(inherited)
                       select Seq(new AccessibilityNode(
                           key,
                           role,
                           named with {
                               Label = replacement || named.Label.Filter(label => !superseded.Contains(label)),
                               LabelledBy = caption.Map(static held => held.Key),
                               Value = accessible.Value.Map(value => value is AccessValue.Ranged ranged
                                   ? ranged with {
                                       Settable = control.Exists(owner => owner.Enabled && owner.Part is Part.Drag drag
                                       && drag.CanAssign(new HitTarget(Tree, owner, layout.Path)))
                                   }
                                   : value),
                           },
                           layout.Style.Phase.Has(StyleState.Disabled) ? []
                               : toSeq((control.Map(owner => Offered(owner, layout.Path)).IfNone([]) + acts).Distinct()).Strict(),
                           layout.Style.Phase,
                           frame,
                           children) { Path = layout.Path, Clip = Some(Tree.Visible(layout.Path).IfNone(SKRect.Empty)) })).IfNone(children);
    }

    private Seq<Act> Offered(PartOwner owner, Seq<Key> path) {
        HitTarget target = new(Tree, owner, path);
        return owner.Enabled ? s_offered.Filter(act => owner.Part is Part.Drag drag
            ? drag.CanPerform(act, target)
            : target.Performed(owner.Part, new Gesture.Perform(act)).IsSome).Strict() : [];
    }
}
