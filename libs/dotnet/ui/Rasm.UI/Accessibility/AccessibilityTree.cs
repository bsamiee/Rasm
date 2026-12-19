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
using Rasm.UI.Typography;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Accessibility;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record AccessibilityNode(Key Key, AccessRole Role, Accessible Spoken, Seq<Act> Actions, Phase Phase, SKRect Frame, Seq<AccessibilityNode> Children) {
    internal Seq<Key> Path { get; init; }
    internal Option<SKRect> Clip { get; init; }
    public int LogicalOrder { get; init; }
    public bool IsNative { get; init; }
    public Option<Key> NativeControl { get; init; }
    public bool IsSecret { get; init; }

    public Key FullPath => Path.IsEmpty ? Key : new Key.Path(Path);

    public Option<SKRect> VisibleFrame => Some(Clip.Map(clip => SKRect.Intersect(Frame, clip)).IfNone(Frame)).Filter(static frame => !frame.IsEmpty);

    public Option<string> Accelerator => Spoken.Shortcut.Map(static shortcut => shortcut.Spelled);

    public bool Secret(Option<TextSession> entering)
        => IsSecret || Spoken.Text.Exists(static text => text.Secret)
            || entering.Exists(session => session.Rules.Secret && (session.Field == Key || session.Field == FullPath));

    public Option<AccessValue> Value(Option<TextSession> entering) => Spoken.Value.Filter(_ => !Secret(entering));

    public Option<AccessText> TextPattern(Option<TextSession> entering) => Spoken.Text.Filter(_ => !Secret(entering));

    public Option<AccessRange> RangePattern => Spoken.Range || Spoken.Value.Bind(static value => value is AccessValue.Ranged ranged
        ? Some(new AccessRange(ranged.Value, ranged.Min, ranged.Max) { Settable = ranged.Settable, Description = ranged.Description })
        : None);
}

public sealed record AccessibilityTree(Seq<AccessibilityNode> Roots, QuantityFormat Format) {
    private static readonly ConditionalWeakTable<AccessibilityTree, Index> s_indexes = [];

    public static AccessibilityTree Empty { get; } = new([], new QuantityFormat(CultureInfo.InvariantCulture));

    public Seq<AccessibilityNode> Flattened => Indexed.Nodes;

    public Seq<AccessibilityNode> NativePlacements => Indexed.Natives.Value;

    public Option<AccessibilityNode> Find(Key key) => Indexed.ByPath.Value.Find(key) || Indexed.ByKey.Value.Find(key);

    public Option<AccessibilityNode> FindByPath(Key fullPath) => Indexed.ByPath.Value.Find(fullPath);

    public HashMap<Key, AccessibilityNode> Parents => Indexed.Parents.Value;

    private Index Indexed => s_indexes.GetValue(this, static tree => new Index(tree.Roots));

    private sealed class Index(Seq<AccessibilityNode> roots) {
        internal Seq<AccessibilityNode> Nodes { get; } = roots.Bind(static root => toSeq(SuperEnumerable.TraverseDepthFirst(root, static node => node.Children))).Strict();

        internal Lazy<HashMap<Key, AccessibilityNode>> ByPath => field ??= new(() =>
            toHashMap(Nodes.DistinctBy(static node => node.FullPath).Select(static node => (node.FullPath, node))));

        internal Lazy<HashMap<Key, AccessibilityNode>> ByKey => field ??= new(() =>
            toHashMap(Nodes.DistinctBy(static node => node.Key).Select(static node => (node.Key, node))));

        internal Lazy<HashMap<Key, AccessibilityNode>> Parents => field ??= new(() =>
            toHashMap(Nodes.Bind(static node => node.Children.Map(child => (child.Key, node)))));

        internal Lazy<Seq<AccessibilityNode>> Natives => field ??= new(() =>
            Nodes.Filter(static node => node.IsNative).Strict());
    }

    // --- [PROJECTION]

    internal static AccessibilityTree Of(HitMap map, PaneTree tree, HashSet<Seq<Key>> open)
        => map.Inert(tree.Pane) switch {
            true => Empty with { Format = tree.Layout.Cascade.Theme.Host.Format },
            false => new(Ordered(new Projection(map, tree, open).Projected([tree.Layout], None, absorbed: false, Accessible.Derived).Run()),
                tree.Layout.Cascade.Theme.Host.Format),
        };

    private static Seq<AccessibilityNode> Ordered(Seq<AccessibilityNode> roots)
        => Numbered(roots, 0).Nodes;

    private static (Seq<AccessibilityNode> Nodes, int Next) Numbered(Seq<AccessibilityNode> nodes, int start)
        => nodes.Fold((Nodes: Seq<AccessibilityNode>(), Next: start), static (acc, node) => {
            (Seq<AccessibilityNode> children, int after) = Numbered(node.Children, acc.Next + 1);
            return (acc.Nodes.Add(node with { LogicalOrder = acc.Next, Children = children }), after);
        });
}

[SmartEnum]
public sealed partial class ElementChange {
    private static readonly Seq<StyleState> s_states = toSeq(Check.Items).Choose(static check => check.State)
        .Add(StyleState.Disabled).Add(StyleState.Refused).Strict();

    public static readonly ElementChange Value = new(static (prior, next) =>
        prior.Spoken.Value != next.Spoken.Value
        || prior.Spoken.Label != next.Spoken.Label
        || prior.Spoken.Help != next.Spoken.Help
        || prior.Spoken.Expanded != next.Spoken.Expanded
        || prior.Spoken.Validation != next.Spoken.Validation
        || prior.Spoken.Range != next.Spoken.Range
        || prior.Spoken.StatusText != next.Spoken.StatusText
        || prior.Spoken.Relations != next.Spoken.Relations
        || prior.Spoken.Grid != next.Spoken.Grid
        || prior.Spoken.Collection != next.Spoken.Collection
        || TextContentDiffers(prior.Spoken.Text, next.Spoken.Text)
        || prior.Actions != next.Actions
        || s_states.Exists(state => prior.Phase.Has(state) != next.Phase.Has(state)));

    public static readonly ElementChange Selection = new(static (prior, next) =>
        Selected(prior) != Selected(next)
        || prior.Spoken.Relations.Bind(static rel => rel.ActiveDescendant) != next.Spoken.Relations.Bind(static rel => rel.ActiveDescendant)
        || prior.Spoken.Text.Bind(static text => text.Selection) != next.Spoken.Text.Bind(static text => text.Selection)
        || prior.Spoken.Text.Bind(static text => text.Marked) != next.Spoken.Text.Bind(static text => text.Marked));

    [UseDelegateFromConstructor]
    internal partial bool Differs(AccessibilityNode prior, AccessibilityNode next);

    private static bool TextContentDiffers(Option<AccessText> prior, Option<AccessText> next)
        => (prior, next) switch {
            ( { IsNone: true }, { IsNone: true }) => false,
            _ => prior.Map(static held => (held.Editable, held.ReadOnly, held.MultiLine, held.Secret, held.Placeholder, held.MaxLength, held.LineCount, held.Invalid))
                != next.Map(static held => (held.Editable, held.ReadOnly, held.MultiLine, held.Secret, held.Placeholder, held.MaxLength, held.LineCount, held.Invalid)),
        };

    private static HashSet<Key> Selected(AccessibilityNode node)
        => toHashSet(node.Children.Filter(static child => child.Phase.Has(StyleState.Chosen)
            || child.Spoken.Collection.Exists(static collection => collection.Selected)).Map(static child => child.FullPath));
}

[SmartEnum]
public sealed partial class DetentKind {
    public static readonly DetentKind Alignment = new();
    public static readonly DetentKind Limit = new();
}

public closed record AccessibilityNotice {
    public sealed record Announced(Key Element, string Text, AccessLive Live) : AccessibilityNotice;

    public sealed record Changed(Key Element, ElementChange Change) : AccessibilityNotice {
        public AccessChangeKind Details { get; init; }
    }

    public sealed record FocusChanged(Key Element) : AccessibilityNotice;

    public sealed record LayoutChanged(Key Element) : AccessibilityNotice {
        public AccessChangeKind Details { get; init; }
    }

    public sealed record Detent(Key Element, DetentKind Kind) : AccessibilityNotice;

    internal static Seq<AccessibilityNotice> Between(Key pane, AccessibilityTree was, AccessibilityTree now, QuantityFormat format) {
        if (ReferenceEquals(was, now)) return [];
        Seq<(Option<AccessibilityNode> From, AccessibilityNode To)> shown = now.Flattened
            .Map(node => (From: was.FindByPath(node.FullPath) || was.Find(node.Key), To: node)).Strict();
        Seq<(AccessibilityNode Before, AccessibilityNode After, AccessChangeKind Diff)> matched = shown
            .Choose(static pair => pair.From.Map(before => (Before: before, After: pair.To, Diff: DiffDetails(before, pair.To)))).Strict();
        bool rootShapeChanged = was.Flattened.Count != shown.Count
            || was.Roots.Map(static node => node.FullPath) != now.Roots.Map(static node => node.FullPath)
            || shown.Exists(static pair => pair.From.IsNone);
        Seq<AccessibilityNode> structurallyChanged = matched
            .Filter(static item => (item.Diff & (AccessChangeKind.Structure | AccessChangeKind.Role | AccessChangeKind.Geometry)) is not AccessChangeKind.None)
            .Map(static item => item.After).Strict();
        Seq<AccessibilityNotice> layoutNotices = rootShapeChanged
            ? [new LayoutChanged(pane) { Details = AccessChangeKind.Structure }]
            : structurallyChanged.IsEmpty
                ? []
                : structurallyChanged.Count <= 4
                    ? structurallyChanged.Map(node => (AccessibilityNotice)new LayoutChanged(node.Key) {
                        Details = matched.Find(item => item.After.FullPath == node.FullPath).Map(static item => item.Diff).IfNone(AccessChangeKind.Geometry),
                    })
                    : [new LayoutChanged(pane) { Details = AccessChangeKind.Structure | AccessChangeKind.Geometry }];
        Seq<AccessibilityNotice> changedNotices = matched.Bind(static item =>
            (from change in toSeq(ElementChange.Items)
             where change.Differs(item.Before, item.After)
             select (AccessibilityNotice)new Changed(item.After.Key, change) { Details = item.Diff }));
        Seq<AccessibilityNotice> announcements = shown
            .Filter(static pair => pair.To.Spoken.Live.Announces && pair.From.ForAll(before =>
                before.Spoken.Label != pair.To.Spoken.Label
                || before.Spoken.Value != pair.To.Spoken.Value
                || before.Spoken.StatusText != pair.To.Spoken.StatusText
                || before.Spoken.Validation != pair.To.Spoken.Validation))
            .Choose(pair => pair.To.Spoken.Spoken(format).Map(text => (AccessibilityNotice)new Announced(pair.To.Key, text, pair.To.Spoken.Live)));
        return changedNotices + layoutNotices + announcements;
    }

    private static AccessChangeKind DiffDetails(AccessibilityNode prior, AccessibilityNode next)
        => Seq<(bool Changed, AccessChangeKind Kind)>(
            (prior.Role != next.Role, AccessChangeKind.Role),
            (prior.Spoken.Label != next.Spoken.Label, AccessChangeKind.Label),
            (prior.Spoken.Help != next.Spoken.Help, AccessChangeKind.Help),
            (prior.Spoken.Validation != next.Spoken.Validation || prior.Phase.Has(StyleState.Refused) != next.Phase.Has(StyleState.Refused), AccessChangeKind.Validation),
            (prior.Spoken.Value != next.Spoken.Value, AccessChangeKind.Value),
            (prior.Spoken.Text != next.Spoken.Text, AccessChangeKind.Text),
            (prior.Spoken.Range != next.Spoken.Range, AccessChangeKind.Range),
            (prior.Spoken.Expanded != next.Spoken.Expanded, AccessChangeKind.Expanded),
            (prior.Phase.Has(StyleState.Disabled) != next.Phase.Has(StyleState.Disabled), AccessChangeKind.Enabled),
            (prior.Actions != next.Actions, AccessChangeKind.Actions),
            (prior.Spoken.Relations != next.Spoken.Relations || prior.Spoken.LabelledBy != next.Spoken.LabelledBy, AccessChangeKind.Relations),
            (prior.Spoken.Live != next.Spoken.Live || prior.Spoken.StatusText != next.Spoken.StatusText, AccessChangeKind.Live),
            (prior.Spoken.Collection != next.Spoken.Collection, AccessChangeKind.Collection),
            (prior.Spoken.Grid != next.Spoken.Grid, AccessChangeKind.Grid),
            (prior.Frame != next.Frame || prior.VisibleFrame != next.VisibleFrame, AccessChangeKind.Geometry),
            (prior.Children.Map(static child => child.FullPath) != next.Children.Map(static child => child.FullPath)
                || prior.IsNative != next.IsNative || prior.NativeControl != next.NativeControl, AccessChangeKind.Structure),
            (ElementChange.Selection.Differs(prior, next), AccessChangeKind.Selection))
            .Fold(AccessChangeKind.None, static (mask, entry) => entry.Changed ? mask | entry.Kind : mask);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file sealed record Projection(HitMap Hits, PaneTree Tree, HashSet<Seq<Key>> Open) {
    private static readonly Seq<Act> s_offered = toSeq(Act.Items).Filter(static act => act.Offered).Strict();
    private static readonly Seq<Act> s_directions = toSeq(Act.Items).Filter(static act => act.Toward.IsSome).Strict();

    private sealed record References(HashMap<Key, Seq<Seq<Key>>> Paths, HashSet<Seq<Key>> Labelled);

    private References Refs => field ??= ReferencesIn(Tree.Layout);

    private static References ReferencesIn(LayoutNode root) {
        Seq<LayoutNode> visible = Visible(root).Strict();
        Seq<(Seq<Key> Source, Key Target, bool IsLabel)> links = visible.Bind(static node =>
            node.View.Spoken.LabelledBy.Map(target => (node.Path, target, true)).ToSeq()
            + node.View.Spoken.Relations.ToSeq().Bind(rel =>
                rel.Controls.Map(target => (node.Path, target, false)).ToSeq()
                + rel.DescribedBy.Map(target => (node.Path, target, false)).ToSeq()
                + rel.ErrorMessage.Map(target => (node.Path, target, false)).ToSeq()
                + rel.ActiveDescendant.Map(target => (node.Path, target, false)).ToSeq()
                + rel.Owns.Map(target => (node.Path, target, false)))).Strict();
        if (links.IsEmpty) return new([], []);
        HashSet<Key> wanted = toHashSet(links.Map(static held => held.Target));
        bool qualified = wanted.Exists(static key => key is Key.Path);
        HashMap<Key, Seq<Seq<Key>>> paths = toHashMap((from node in visible
                                                       let local = node.Path.Last
                                                       from key in local.ToSeq() + (qualified ? Some<Key>(new Key.Path(node.Path)).Filter(path => local != Some(path)).ToSeq() : [])
                                                       where wanted.Contains(key)
                                                       select (Key: key, node.Path)).GroupBy(static held => held.Key, static held => held.Path)
            .Select(static group => (group.Key, toSeq(group).Strict())));
        return new(paths, toHashSet(links.Filter(static held => held.IsLabel)
            .Choose(held => ResolveTarget(paths, held.Source, held.Target).Filter(path => path != held.Source))));
    }

    private static Option<Seq<Key>> ResolveTarget(HashMap<Key, Seq<Seq<Key>>> paths, Seq<Key> source, Key target)
        => paths.Find(target).Bind(matches => matches.Find(path => path.Last != Some(target))
            || Some(matches.AsEnumerable().MaxBy(path => source.AsSpan().CommonPrefixLength(path.AsSpan()))));

    private Option<Key> ResolvedKey(Seq<Key> source, Option<Key> target)
        => target.Bind(key => ResolveTarget(Refs.Paths, source, key).Map(static path => (Key)new Key.Path(path)) || Some(key));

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

    private (Key Key, Accessible Spoken, Seq<Act> Acts, bool Native, Option<Key> NativeControl) Labeled(LayoutNode layout, bool absorbed) {
        Key path = new Key.Path(layout.Path);
        bool plain = !absorbed && layout.View.Behavior.Link.IsNone;
        bool secret = IsSecretLayout(layout);
        Accessible linked = layout.View.Behavior.Link.Filter(_ => !absorbed).Map(static _ => Accessible.Derived with { Role = AccessRole.Link }).IfNone(Accessible.Derived);
        (Key Key, Accessible Shown, Seq<Act> Acts, bool Native, Option<Key> NativeControl) viewed = layout.View switch {
            View.Opening { Trigger: var trigger } => (path, trigger.AnchorRole
                .Map(role => Accessible.Derived with { Role = role, Expanded = Open.Contains(layout.Path) }).IfNone(linked), trigger.Acts, false, None),
            View.Native { Control: var control } => (control, Accessible.Derived with { Role = layout.View.Spoken.Role | Some(AccessRole.Group) }, [], true, Some(control)),
            View.Scroll when plain => Tree.ScrollerAt(layout.Path).Map(scroller => (path, Accessible.Derived with {
                Role = AccessRole.ScrollArea,
                Value = Some(scroller.Overflow.Max).Filter(static extent => extent > 0f).Map<AccessValue>(extent => new AccessValue.Ranged(scroller.Value, 0f, extent)),
                Range = Some(scroller.Overflow.Max).Filter(static extent => extent > 0f)
                    .Map(extent => new AccessRange(scroller.Value, 0d, extent) { SmallStep = scroller.Step, LargeStep = scroller.Page, Settable = true }),
                Orientation = scroller.Axis,
            }, s_directions.Filter(act => act.Toward.Bind(scroller.Navigated)
                .Exists(value => scroller.Overflow.Clamped(value) != scroller.Value)), false, Option<Key>.None)).IfNone((path, Accessible.Derived, [], false, None)),
            View.Text { Content: var content } when plain && !secret
                => (path, !Refs.Labelled.IsEmpty && layout.Path.Inits.Exists(Refs.Labelled.Contains)
                    ? Accessible.Derived with { Role = AccessRole.Text, Value = Some<AccessValue>(new AccessValue.Text(content)) }
                    : Accessible.Derived with { Role = AccessRole.Text, Label = content }, [], false, None),
            View.Plotted { Crosshair.IsSome: true } when plain && layout.Preorder.Exists(static mark => mark.View.Key.IsSome && mark.View.Inspectable.IsSome)
                => (path, Accessible.Derived with { Role = AccessRole.Image },
                    s_directions.Filter(act => act.Toward.Exists(bearing => layout.Preorder.Exists(mark =>
                        mark.View.Key.IsSome && mark.View.Inspectable.Exists(figure => figure.Walks(bearing.Along))))), false, None),
            View.Glyph or View.Image when plain => (path, layout.View.Spoken.Label
                .Map(static _ => Accessible.Derived with { Role = AccessRole.Image }).IfNone(Accessible.Derived), [], false, None),
            View.Flex or View.Grid or View.List or View.Scroll or View.Layers or View.Fitted or View.Overflowing or View.Plotted
                or View.Mark or View.Text or View.Glyph or View.Image or View.Component => (path, linked, [], false, None),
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
            layout.View.Behavior.Menu.IsEmpty ? viewed.Acts : viewed.Acts.Add(Act.ShowMenu),
            viewed.Native,
            viewed.NativeControl);
    }

    private static bool Masked(LayoutNode layout, Option<int> part = default)
        => layout is LayoutNode.Text text && text.Typeset.Paragraph.Passage.Faces
            .Exists(face => face.Style.ReplacementCharacter is not '\0' && (part.IsNone || face.Style.Part == part));

    private static bool IsSecretLayout(LayoutNode layout)
        => Masked(layout)
            || layout.View.Spoken.Text.Exists(static text => text.Secret)
            || layout.View.Behavior.Part.Exists(static part => part is Part.Enter { Rules.Secret: true } or Part.Select { Secret: true })
            || layout.TextNode.Exists(static text => Masked(text));

    private static Option<string> Contents(LayoutNode layout)
        => IsSecretLayout(layout)
            ? None
            : Accessible.Joined(Visible(layout).Choose(static node => node.TextNode.Filter(static text => !Masked(text)).Map(static text => text.Written.Content)));

    private Trampoline<Seq<AccessibilityNode>> Described(LayoutNode layout, Option<(PartOwner Owner, HashSet<Seq<Key>> Offers)> owner,
        bool absorbed, Accessible inherited, HashSet<string> superseded) {
        Option<(PartOwner Owner, HashSet<Seq<Key>> Offers)> here = Hits.PartAt(layout.Path).Map(static held => (Owner: held, Offers: held.Part.Offers(held.Layout)));
        Option<(PartOwner Owner, HashSet<Seq<Key>> Offers)> owning = here || owner;
        (Key key, Accessible accessible, Seq<Act> acts, bool isNative, Option<Key> nativeControl) = Labeled(layout, absorbed || here.IsSome);
        bool secret = IsSecretLayout(layout);
        Option<PartOwner> control = owning.Filter(held => held.Offers.Contains(layout.Path)).Map(static held => held.Owner);
        Option<(Key Key, Option<string> Text)> caption = (accessible.LabelledBy || inherited.LabelledBy)
            .Bind(label => ResolveTarget(Refs.Paths, layout.Path, label)).Filter(path => path != layout.Path).Bind(Tree.Index.Find)
            .Map(static held => (Key: (Key)new Key.Path(held.Path), Text: Contents(held)));
        Option<string> replacement = caption.Bind(static held => held.Text);
        HashSet<string> replaced = (accessible.Label || inherited.Label)
            .Filter(label => replacement.Exists(text => !string.Equals(text, label, StringComparison.Ordinal)))
            .Map(superseded.TryAdd).IfNone(superseded);
        bool covered = isNative || here.IsSome || accessible.Role.Map(static role => role.NamedByContents).IfNone(absorbed);

        Trampoline<Seq<AccessibilityNode>> nestedStep = isNative
            ? Trampoline.Pure(Seq<AccessibilityNode>())
            : Projected(layout.Children, owning, covered, accessible.Role
                .Map(static _ => Accessible.Derived)
                .IfNone(() => (Accessible.Derived with {
                    Label = accessible.Label,
                    Help = accessible.Help,
                    Shortcut = accessible.Shortcut,
                    LabelledBy = accessible.LabelledBy,
                }).Combine(inherited)), replaced);

        return from nested in nestedStep
               let inlineParts = isNative ? Seq<AccessibilityNode>() : layout.TextNode.Map(text => toSeq(text.Typeset.Parts.Keys).Choose(head =>
                   from partOwner in Hits.PartAt(layout.Path.Add(new Key.Position((uint)head)))
                   let span = text.Written.Spans[head]
                   let spanRole = span.Role.Exists(static held => held.Is(StyleRole.Link)) ? AccessRole.Link : AccessRole.Button
                   let spanMasked = Masked(text, head)
                   let spanLabel = spanMasked ? None
                       : Some(string.Concat(text.Written.Spans.Skip(head).TakeWhile(held => held.Part == span.Part).Map(static held => held.Text)).Trim())
                   select new AccessibilityNode(
                       new Key.Path(partOwner.Path),
                       spanRole,
                       Accessible.Derived with { Role = spanRole, Label = spanLabel },
                       Offered(partOwner, partOwner.Path),
                       Phase.Of(layout.Style.Phase.Marks.Add(layout.Style.Phase.Tone).Union(span.States)),
                       partOwner.Bounds,
                       []) {
                       Path = partOwner.Path,
                       Clip = Some(Tree.Visible(partOwner.Path).IfNone(SKRect.Empty)),
                       IsSecret = spanMasked,
                   })).IfNone([])
               let rawChildren = (nested + inlineParts).Strict()
               let children = EnrichedChildren(layout, accessible.Role, rawChildren)
               select (from role in accessible.Role
                       from frame in Tree.Frame(layout.Path)
                       let named = accessible
                           .Combine(Accessible.Derived with { Label = !secret && role.NamedByContents && !(role == AccessRole.Text && accessible.Value.IsSome) ? Contents(layout) : None })
                           .Combine(inherited)
                       let derivedValue = secret ? Option<AccessValue>.None : accessible.Value.Map(value => value is AccessValue.Ranged ranged
                           ? ranged with {
                               Settable = control.Exists(partOwner => partOwner.Enabled && partOwner.Part is Part.Drag drag
                                   && drag.CanAssign(new HitTarget(Tree, partOwner, layout.Path))),
                           }
                           : value)
                       let derivedText = DeriveText(layout, control, named.Text, secret)
                       let derivedRange = named.Range || derivedValue.Bind(static value => value is AccessValue.Ranged ranged
                           ? Some(new AccessRange(ranged.Value, ranged.Min, ranged.Max) { Settable = ranged.Settable, Description = ranged.Description })
                           : None)
                       let derivedValidation = DeriveValidation(layout, control, named.Validation)
                       let derivedRelations = ResolveRelations(layout.Path, named.Relations, control, children)
                       let derivedCollection = DeriveCollection(layout, role, named.Collection, children)
                       let derivedGrid = DeriveGrid(layout, role, named.Grid, children)
                       select Seq(new AccessibilityNode(
                           key,
                           role,
                           named with {
                               Label = replacement || named.Label.Filter(label => !superseded.Contains(label)),
                               LabelledBy = caption.Map(static held => held.Key),
                               Value = derivedValue,
                               Text = derivedText,
                               Range = derivedRange,
                               Validation = derivedValidation,
                               Relations = derivedRelations,
                               Collection = derivedCollection,
                               Grid = derivedGrid,
                           },
                           layout.Style.Phase.Has(StyleState.Disabled) || isNative ? []
                               : toSeq((control.Map(partOwner => Offered(partOwner, layout.Path)).IfNone([]) + acts).Distinct()).Strict(),
                           layout.Style.Phase,
                           frame,
                           children) {
                           Path = layout.Path,
                           Clip = Some(Tree.Visible(layout.Path).IfNone(SKRect.Empty)),
                           IsNative = isNative,
                           NativeControl = nativeControl,
                           IsSecret = secret,
                       })).IfNone(children);
    }

    private Seq<AccessibilityNode> EnrichedChildren(LayoutNode parent, Option<AccessRole> parentRole, Seq<AccessibilityNode> children) {
        if (children.IsEmpty) return children;
        Option<View.List> virtualList = parent.View.Case<View.List>();
        bool isCollection = parentRole.Exists(static role => role == AccessRole.List || role == AccessRole.RadioGroup
            || role == AccessRole.TabList || role == AccessRole.Menu || role == AccessRole.Tree);
        if (virtualList.IsNone && !isCollection) return children;
        int total = virtualList.Map(static list => list.Keys.Count).IfNone(children.Count);
        return children.Map((child, index) => {
            Option<Key> itemKey = child.Path.At(parent.Path.Count);
            Option<int> position = virtualList.Bind(list => itemKey.Bind(key => list.Keys.Position(key))).Map(static zero => zero + 1)
                || Some(index + 1);
            AccessCollection extra = new() {
                PositionInSet = position,
                SetSize = Some(total),
                VirtualKey = virtualList.IsSome ? itemKey : None,
                Virtualized = virtualList.IsSome,
                Selected = child.Phase.Has(StyleState.Chosen),
            };
            return child with {
                Spoken = child.Spoken with {
                    Collection = child.Spoken.Collection.Map(held => held.Combine(extra)).IfNone(extra),
                },
            };
        }).Strict();
    }

    private static Option<AccessText> DeriveText(LayoutNode layout, Option<PartOwner> control, Option<AccessText> existing, bool secret) {
        Option<AccessText> derived = control.Bind(owner => owner.Part switch {
            Part.Enter enter => Some(new AccessText {
                Editable = owner.Enabled && enter.Text.Settable,
                ReadOnly = !enter.Text.Settable,
                MultiLine = enter.Rules.Lines > 1,
                Secret = secret || enter.Rules.Secret,
                Placeholder = enter.Rules.Placeholder,
                MaxLength = enter.Rules.Length,
                Selection = secret || enter.Rules.Secret ? None : enter.Selection.Bind(static bound => bound.Value).Map(static sel => sel.Range),
                Marked = secret || enter.Rules.Secret ? None : enter.Selection.Bind(static bound => bound.Value).Bind(static sel => sel.Marked),
                Affinity = enter.Selection.Bind(static bound => bound.Value).Map(static sel => sel.Affinity).IfNone(CaretAffinity.Leading),
                Clauses = secret || enter.Rules.Secret ? [] : enter.Selection.Bind(static bound => bound.Value).Map(static sel => sel.Clauses).IfNone([]),
                LineCount = layout.TextNode.Map(static text => int.Max(1, text.Typeset.Lines.Count)).IfNone(1),
                Invalid = enter.Text.Refused.IsSome || layout.Style.Phase.Has(StyleState.Refused),
            }),
            Part.Select select => Some(new AccessText {
                Editable = false,
                ReadOnly = true,
                MultiLine = layout.TextNode.Exists(static text => text.Typeset.Lines.Count > 1),
                Secret = secret || select.Secret,
                Selection = secret || select.Secret ? None : select.Selection.Value.Map(static sel => sel.Range),
                Affinity = select.Selection.Value.Map(static sel => sel.Affinity).IfNone(CaretAffinity.Leading),
                LineCount = layout.TextNode.Map(static text => int.Max(1, text.Typeset.Lines.Count)).IfNone(1),
            }),
            _ => None,
        });
        Option<AccessText> combined = existing | derived;
        return secret
            ? combined.Map(static text => text with { Secret = true, Selection = None, Marked = None, Clauses = [] })
            : combined;
    }

    private static Option<AccessValidation> DeriveValidation(LayoutNode layout, Option<PartOwner> control, Option<AccessValidation> existing) {
        Option<Error> refused = control.Bind(static owner => owner.Part switch {
            Part.Enter enter => enter.Text.Refused,
            _ => Option<Error>.None,
        });
        bool invalid = layout.Style.Phase.Has(StyleState.Refused) || refused.IsSome;
        return existing.Map(held => invalid ? held with { Invalid = true, Message = held.Message | refused.Map(static err => err.Message) } : held)
            | (invalid ? Some(new AccessValidation(Invalid: true) { Message = refused.Map(static err => err.Message) }) : None);
    }

    private Option<AccessRelations> ResolveRelations(Seq<Key> path, Option<AccessRelations> relations, Option<PartOwner> control, Seq<AccessibilityNode> children) {
        Option<Key> active = relations.Bind(static rel => rel.ActiveDescendant)
            || control.Bind(static owner => owner.Part is Part.Choose choose ? choose.Led(owner.Layout).Map(static lead => (Key)new Key.Path(lead)) : None)
            || children.Find(static child => child.Phase.Has(StyleState.Chosen)).Map(static child => child.FullPath);
        return relations.Map(rel => new AccessRelations {
            Controls = ResolvedKey(path, rel.Controls),
            DescribedBy = ResolvedKey(path, rel.DescribedBy),
            ErrorMessage = ResolvedKey(path, rel.ErrorMessage),
            ActiveDescendant = ResolvedKey(path, rel.ActiveDescendant) || active,
            Owns = rel.Owns.Choose(key => ResolvedKey(path, Some(key))).Strict(),
        }) | active.Map(static key => new AccessRelations { ActiveDescendant = Some(key) });
    }

    private static Option<AccessCollection> DeriveCollection(LayoutNode layout, AccessRole role, Option<AccessCollection> existing, Seq<AccessibilityNode> children) {
        bool isListLike = role == AccessRole.List || role == AccessRole.RadioGroup || role == AccessRole.TabList || role == AccessRole.Menu || role == AccessRole.Tree;
        if (!isListLike) return existing;
        Option<View.List> virtualList = layout.View.Case<View.List>();
        AccessCollection derived = new() {
            SetSize = Some(virtualList.Map(static list => list.Keys.Count).IfNone(children.Count)),
            Virtualized = virtualList.IsSome,
            MultiSelectable = role == AccessRole.List && layout.View.Behavior.Part.Exists(static part => part is Part.Choose { Chosen.IsSome: true }),
        };
        return existing.Map(held => held.Combine(derived)).IfNone(derived);
    }

    private static Option<AccessGrid> DeriveGrid(LayoutNode layout, AccessRole role, Option<AccessGrid> existing, Seq<AccessibilityNode> children) {
        if (role == AccessRole.Grid) {
            int rows = children.Count(static child => child.Role == AccessRole.Row);
            int cols = children.Find(static child => child.Role == AccessRole.Row).Map(static row => row.Children.Count).IfNone(0);
            AccessGrid derived = new() {
                RowCount = rows > 0 ? Some(rows) : None,
                ColumnCount = cols > 0 ? Some(cols) : None,
            };
            return existing.Map(held => held.Combine(derived)).IfNone(derived);
        }

        return existing;
    }

    private Seq<Act> Offered(PartOwner owner, Seq<Key> path) {
        HitTarget target = new(Tree, owner, path);
        return owner.Enabled ? s_offered.Filter(act => owner.Part.CanPerform(act, target)).Strict() : [];
    }
}
