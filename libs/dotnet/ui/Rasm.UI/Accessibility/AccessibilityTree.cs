using System.Globalization;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rasm.UI.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Accessibility;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record AccessibilityNode(Key Key, AccessRole Role, Accessible Spoken, Seq<Act> Actions, Phase Phase, SKRect Frame, Seq<AccessibilityNode> Children) {
    internal Seq<Key> Path { get; init; }

    public Option<string> Accelerator => Spoken.Shortcut.Map(static shortcut => shortcut.Spelled);

    public bool Secret(Option<TextSession> entering) => entering.Exists(session => session.Rules.Secret && session.Field == Key);

    public Option<AccessValue> Value(Option<TextSession> entering) => Spoken.Value.Filter(_ => !Secret(entering));
}

public sealed record AccessibilityTree(Seq<AccessibilityNode> Roots, QuantityFormat Format) {
    public static AccessibilityTree Empty { get; } = new([], new QuantityFormat(CultureInfo.InvariantCulture));

    public Seq<AccessibilityNode> Flattened => Roots.Bind(static root => toSeq(SuperEnumerable.TraverseDepthFirst(root, static node => node.Children)));

    public Option<AccessibilityNode> Find(Key key) => Flattened.Find(node => node.Key == key);

    public HashMap<Key, AccessibilityNode> Parents => toHashMap(Flattened.Bind(static node => node.Children.Map(child => (child.Key, node))));

    // --- [PROJECTION]

    internal static AccessibilityTree Of(HitMap map, PaneTree tree, HashSet<Seq<Key>> open)
        => map.Inert(tree.Pane) switch {
            true => Empty with { Format = tree.Layout.Cascade.Theme.Host.Format },
            false => new(new Projection(map, tree, open).Projected([tree.Layout], None, absorbed: false, Accessible.Derived).Run(), tree.Layout.Cascade.Theme.Host.Format),
        };

    internal static bool Presents(HitMap map, Seq<Key> path)
        => map.Tree(path).Exists(tree => !map.Inert(tree.Pane) && tree.Frame(path).IsSome
            && path.Inits.ForAll(prefix => tree.Index.Find(prefix).ForAll(static node => node.View.Style.Opacity != Fraction.MinValue))
            && tree.Index.Find(path)
            .Map(layout => new Projection(map, tree, []) is var projection && projection.Labeled(layout, projection.Absorbed(path)).Spoken.Role.IsSome)
            .IfNone(() => map.PartAt(path).IsSome));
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
        HashMap<Key, AccessibilityNode> prior = toHashMap(was.Flattened.Map(static node => (node.Key, node)));
        Seq<(Option<AccessibilityNode> From, AccessibilityNode To)> shown = now.Flattened.Map(node => (From: prior.Find(node.Key), To: node)).Strict();
        bool rearranged = prior.Count != shown.Count || was.Roots.Map(static node => node.Key) != now.Roots.Map(static node => node.Key)
            || shown.Exists(static pair => pair.From.ForAll(before => before.Frame != pair.To.Frame || before.Role != pair.To.Role
                || before.Children.Map(static node => node.Key) != pair.To.Children.Map(static node => node.Key)));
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

    private readonly Lazy<HashMap<Key, Seq<Seq<Key>>>> _labels = new(() => toHashMap(Tree.Layout.Preorder
        .Choose(static layout => layout.View.Spoken.LabelledBy).Distinct()
        .Map(key => (key, Tree.Layout.Preorder.Map(static layout => layout.Path).Filter(key.Ends).Strict()))));

    private Lazy<HashSet<Seq<Key>>> Captions => field ??= new(() => toHashSet(Tree.Layout.Preorder.Choose(layout =>
        layout.View.Spoken.LabelledBy.Bind(label => Caption(layout.Path, label)))));

    private Option<Seq<Key>> Caption(Seq<Key> source, Key label)
        => _labels.Value.Find(label).Bind(paths => paths.Find(path => path.Last != Some(label))
            || toSeq(paths.MaxItemsBy(path => source.AsSpan().CommonPrefixLength(path.AsSpan()))).Head);

    internal Trampoline<Seq<AccessibilityNode>> Projected(Seq<LayoutNode> layouts, Option<(PartOwner Owner, HashSet<Seq<Key>> Offers)> owner,
        bool absorbed, Accessible inherited, Seq<AccessibilityNode> projected = default)
        => Trampoline.More(() => layouts.Head.Match(
            Some: layout => layout.View.Style.Opacity == Fraction.MinValue
                ? Projected(layouts.Tail, owner, absorbed, inherited, projected)
                : Described(layout, owner, absorbed, inherited)
                    .Bind(described => Projected(layouts.Tail, owner, absorbed, inherited, projected + described)),
            None: () => Trampoline.Pure(projected)));

    internal bool Absorbed(Seq<Key> path)
        => path.Inits.Filter(prefix => !prefix.IsEmpty && prefix.Count < path.Count)
            .Fold(initialState: false, (absorbed, prefix) => Hits.PartAt(prefix).IsSome || Tree.Index.Find(prefix).Map(layout => Passed(layout, absorbed)).IfNone(absorbed))
            || Hits.PartAt(path).IsSome;

    private bool Passed(LayoutNode layout, bool absorbed) => Labeled(layout, absorbed).Spoken.Role.Map(static role => role.NamedByContents).IfNone(absorbed);

    internal (Key Key, Accessible Spoken, Seq<Act> Acts) Labeled(LayoutNode layout, bool absorbed) {
        Key path = new Key.Path(layout.Path);
        bool plain = !absorbed && layout.View.Behavior.Link.IsNone;
        Accessible linked = layout.View.Behavior.Link.Filter(_ => !absorbed).Map(static _ => Accessible.Derived with { Role = AccessRole.Link }).IfNone(Accessible.Derived);
        (Key Key, Accessible Shown, Seq<Act> Acts) viewed = layout.View switch {
            View.Opening { Trigger: var trigger } => (path, trigger.AnchorRole
                .Map(role => Accessible.Derived with { Role = role, Expanded = Open.Contains(layout.Path) }).IfNone(linked), trigger.Acts),
            View.Native { Control: var control } => (control, linked, []),
            View.Scroll when plain => (path, Tree.ScrollerAt(layout.Path).Map(static scroller => Accessible.Derived with {
                Role = AccessRole.ScrollArea,
                Value = Some(scroller.Overflow.Max).Filter(static extent => extent > 0f).Map<AccessValue>(extent => new AccessValue.Ranged(scroller.Value, 0f, extent)),
                Orientation = scroller.Axis,
            }).IfNone(Accessible.Derived), []),
            View.Text { Content: var content } when plain && !Masked(layout)
                => (path, layout.Path.Inits.Exists(Captions.Value.Contains)
                    ? Accessible.Derived with { Role = AccessRole.Text, Value = Some<AccessValue>(new AccessValue.Text(content)) }
                    : Accessible.Derived with { Role = AccessRole.Text, Label = content }, []),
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
             let spacing = layout.Within(StyleRole.Tick)[StyleLength.Spacing]
             select described with {
                 Chart = chart with {
                     Axes = chart.Axes.Map(axis => frame.Plane.Dimensions.Find(held => held.Axis == axis.Axis)
                         .Map(held => axis with {
                             Gridlines = held.Axis.Ticks(spacing / frame.Pixels(held.Along))
                                 .Filter(static tick => tick.Major).Map(static tick => tick.Value),
                         })
                         .IfNone(axis)),
                 },
             }).IfNone(described),
            layout.View.Behavior.Menu.IsEmpty ? viewed.Acts : viewed.Acts.Add(Act.ShowMenu));
    }

    private static bool Masked(LayoutNode layout, Option<int> part = default)
        => layout is LayoutNode.Text text && text.Typeset.Paragraph.Passage.Faces
            .Exists(face => face.Style.ReplacementCharacter is not '\0' && (part.IsNone || face.Style.Part == part));

    private static Option<string> Contents(LayoutNode layout)
        => Accessible.Joined(layout.Preorder.Choose(static node => node.TextNode.Filter(static text => !Masked(text)).Map(static text => text.Written.Content)));

    private Trampoline<Seq<AccessibilityNode>> Described(LayoutNode layout, Option<(PartOwner Owner, HashSet<Seq<Key>> Offers)> owner, bool absorbed, Accessible inherited) {
        Option<(PartOwner Owner, HashSet<Seq<Key>> Offers)> here = Hits.PartAt(layout.Path).Map(static held => (Owner: held, Offers: held.Part.Offers(held.Layout)));
        Option<(PartOwner Owner, HashSet<Seq<Key>> Offers)> owning = here || owner;
        (Key key, Accessible accessible, Seq<Act> acts) = Labeled(layout, absorbed || here.IsSome);
        Option<(Key Key, Option<string> Text)> caption = (accessible.LabelledBy || inherited.LabelledBy).Bind(label => Caption(layout.Path, label)).Bind(Tree.Index.Find)
            .Map(static held => (Key: (Key)new Key.Path(held.Path), Text: Contents(held)));
        bool covered = here.IsSome || accessible.Role.Map(static role => role.NamedByContents).IfNone(absorbed);
        return from nested in Projected(layout.Children, owning, covered, accessible.Role
                   .Map(static _ => Accessible.Derived)
                   .IfNone(() => (Accessible.Derived with {
                       Label = accessible.Label,
                       Help = accessible.Help,
                       Shortcut = accessible.Shortcut,
                       LabelledBy = accessible.LabelledBy,
                   }).Combine(inherited)))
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
                       []) { Path = owner.Path })).IfNone([])).Strict()
               select (from role in accessible.Role
                       from frame in Tree.Frame(layout.Path)
                       select Seq(new AccessibilityNode(
                           key,
                           role,
                           (Accessible.Derived with { Label = role.NamedByContents ? None : caption.Bind(static held => held.Text) })
                               .Combine(accessible)
                               .Combine(Accessible.Derived with { Label = role.NamedByContents && !(role == AccessRole.Text && accessible.Value.IsSome) ? Contents(layout) : None })
                               .Combine(inherited) with { LabelledBy = caption.Map(static held => held.Key) },
                           toSeq((owning.Filter(held => held.Offers.Contains(layout.Path)).Map(held => Offered(held.Owner, layout.Path)).IfNone([]) + acts).Distinct()),
                           layout.Style.Phase,
                           frame,
                           children) { Path = layout.Path })).IfNone(children);
    }

    private Seq<Act> Offered(PartOwner owner, Seq<Key> path) {
        HitTarget target = new(Tree, owner, path);
        return s_offered.Filter(act => target.Performed(owner.Part, new Gesture.Perform(act)).IsSome);
    }
}
