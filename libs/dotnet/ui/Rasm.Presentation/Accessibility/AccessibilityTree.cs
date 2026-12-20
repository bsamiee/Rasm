using System.Globalization;
using System.Runtime.CompilerServices;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Input;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Mounting;
using Rasm.Presentation.Parts;
using Rasm.Presentation.Plotting;
using Rasm.Presentation.Styling;
using Rasm.Presentation.Typography;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Presentation.Accessibility;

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

    public Option<AccessRange> RangePattern => Spoken.Range || AccessRange.From(Spoken.Value);

    internal bool Selected => Phase.Has(StyleState.Chosen) || Spoken.Collection.Exists(static collection => collection.Selected);
}

public sealed record AccessibilityTree(Seq<AccessibilityNode> Roots, QuantityFormat Format) {
    private static readonly ConditionalWeakTable<AccessibilityTree, Index> s_indexes = [];

    public static AccessibilityTree Empty { get; } = new([], new QuantityFormat(CultureInfo.InvariantCulture));

    public Seq<AccessibilityNode> Flattened => Indexed.Nodes;

    public Seq<AccessibilityNode> NativePlacements => Indexed.Natives.Value;

    public Option<AccessibilityNode> Find(Key key) => FindByPath(key) || Indexed.ByKey.Value.Find(key);

    public Option<AccessibilityNode> FindByPath(Key fullPath) => Indexed.ByPath.Value.Find(fullPath);

    public HashMap<Key, AccessibilityNode> Parents => Indexed.Parents.Value;

    private Index Indexed => s_indexes.GetValue(this, static tree => new Index(tree.Roots));

    private sealed class Index(Seq<AccessibilityNode> roots) {
        internal Seq<AccessibilityNode> Nodes { get; } = roots.Bind(static root => toSeq(SuperEnumerable.TraverseDepthFirst(root, static node => node.Children))).Strict();

        internal Lazy<HashMap<Key, AccessibilityNode>> ByPath => field ??= new(() =>
            toHashMap(Nodes.Map(static node => (node.FullPath, node)).DistinctBy(static pair => pair.FullPath)));

        internal Lazy<HashMap<Key, AccessibilityNode>> ByKey => field ??= new(() =>
            toHashMap(Nodes.GroupBy(static node => node.Key)
                .Where(static group => group.Exactly(1)).Select(static group => (group.Key, group.First()))));

        internal Lazy<HashMap<Key, AccessibilityNode>> Parents => field ??= new(() =>
            toHashMap(Nodes.Bind(static node => node.Children.Map(child => (child.Key, node))).DistinctBy(static pair => pair.Key)));

        internal Lazy<Seq<AccessibilityNode>> Natives => field ??= new(() =>
            Nodes.Filter(static node => node.IsNative).Strict());
    }

    // --- [PROJECTION]

    internal static AccessibilityTree Of(HitMap map, PaneTree tree, HashSet<Seq<Key>> open)
        => new(map.Inert(tree.Pane) ? [] : new Projection(map, tree, open).Projected([tree.Layout], None, absorbed: false, Accessible.Derived, 0).Run().Nodes,
            tree.Layout.Cascade.Theme.Host.Format);
}

[SmartEnum]
public sealed partial class ElementChange {
    public static readonly ElementChange Value = new();
    public static readonly ElementChange Selection = new();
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
        const AccessChangeKind LayoutChanges = AccessChangeKind.Structure | AccessChangeKind.Role | AccessChangeKind.Geometry;
        bool same = ReferenceEquals(was, now);
        Seq<(AccessibilityNode Node, Option<AccessChangeKind> Diff)> shown = same ? [] : now.Flattened.Map(node =>
            (Node: node, Diff: was.FindByPath(node.FullPath).Map(before => Changes(before, node)))).Strict();
        Seq<(AccessibilityNode Node, AccessChangeKind Diff)> changed = shown.Choose(static row => row.Diff
            .Filter(static diff => diff is not AccessChangeKind.None).Map(diff => (row.Node, Diff: diff))).Strict();
        Seq<AccessibilityNotice> edits = changed.Bind(static row => {
            AccessChangeKind value = row.Diff & ~(LayoutChanges | AccessChangeKind.Selection);
            Seq<AccessibilityNotice> values = value is AccessChangeKind.None ? [] : [new Changed(row.Node.FullPath, ElementChange.Value) { Details = value }];
            return row.Diff.HasFlag(AccessChangeKind.Selection)
                ? values.Add(new Changed(row.Node.FullPath, ElementChange.Selection) { Details = AccessChangeKind.Selection })
                : values;
        });
        Seq<AccessibilityNotice> layouts = changed.Filter(static row => (row.Diff & LayoutChanges) is not AccessChangeKind.None).Strict() switch {
            _ when same => [],
            _ when was.Flattened.Count != shown.Count || shown.Exists(static row => row.Diff.IsNone)
                || was.Roots.Map(static node => node.FullPath) != now.Roots.Map(static node => node.FullPath)
                => [new LayoutChanged(pane) { Details = AccessChangeKind.Structure }],
            { Count: > 4 } rows => [new LayoutChanged(pane) { Details = rows.Fold(AccessChangeKind.Structure, static (mask, row) => mask | (row.Diff & LayoutChanges)) }],
            var rows => rows.Map<AccessibilityNotice>(static row => new LayoutChanged(row.Node.FullPath) { Details = row.Diff & LayoutChanges }),
        };
        Seq<AccessibilityNotice> announcements = shown
            .Filter(static row => row.Node.Spoken.Live.Announces && row.Diff.ForAll(static diff =>
                (diff & (AccessChangeKind.Label | AccessChangeKind.Value | AccessChangeKind.Live | AccessChangeKind.Validation)) is not AccessChangeKind.None))
            .Choose(row => row.Node.Spoken.Spoken(format).Map<AccessibilityNotice>(text => new Announced(row.Node.FullPath, text, row.Node.Spoken.Live)));
        return edits + layouts + announcements;
    }

    private static AccessChangeKind Changes(AccessibilityNode prior, AccessibilityNode next) {
        Accessible before = prior.Spoken;
        Accessible after = next.Spoken;
        bool value = before.Value != after.Value;
        return Seq<(bool Changed, AccessChangeKind Kind)>(
            (prior.Role != next.Role, AccessChangeKind.Role),
            (before.Label != after.Label, AccessChangeKind.Label),
            (before.Help != after.Help, AccessChangeKind.Help),
            (before.Validation != after.Validation || StateChanged(StyleState.Refused), AccessChangeKind.Validation),
            (value || StateChanged(StyleState.Chosen) || StateChanged(StyleState.Mixed), AccessChangeKind.Value),
            ((value && (before.Text.IsSome || after.Text.IsSome)) || before.Text.Map(Attributes) != after.Text.Map(Attributes), AccessChangeKind.Text),
            (before.Range != after.Range || before.Orientation != after.Orientation, AccessChangeKind.Range),
            (before.Expanded != after.Expanded, AccessChangeKind.Expanded),
            (StateChanged(StyleState.Disabled), AccessChangeKind.Enabled),
            (prior.Actions != next.Actions || before.Shortcut != after.Shortcut, AccessChangeKind.Actions),
            (before.Relations != after.Relations || before.LabelledBy != after.LabelledBy, AccessChangeKind.Relations),
            (before.Live != after.Live || before.StatusText != after.StatusText, AccessChangeKind.Live),
            (before.Collection != after.Collection, AccessChangeKind.Collection),
            (before.Grid != after.Grid, AccessChangeKind.Grid),
            (prior.Frame != next.Frame || prior.VisibleFrame != next.VisibleFrame, AccessChangeKind.Geometry),
            (prior.Children.Map(static child => child.FullPath) != next.Children.Map(static child => child.FullPath)
                || prior.IsNative != next.IsNative || prior.NativeControl != next.NativeControl, AccessChangeKind.Structure),
            (Selected(prior) != Selected(next) || before.Relations.Bind(static rel => rel.ActiveDescendant) != after.Relations.Bind(static rel => rel.ActiveDescendant)
                || Cursor(before) != Cursor(after), AccessChangeKind.Selection))
            .Fold(AccessChangeKind.None, static (mask, entry) => entry.Changed ? mask | entry.Kind : mask);

        bool StateChanged(StyleState state) => prior.Phase.Has(state) != next.Phase.Has(state);

        static HashSet<Key> Selected(AccessibilityNode node) => toHashSet(node.Children.Filter(static child => child.Selected).Map(static child => child.FullPath));

        static (bool Editable, bool ReadOnly, bool MultiLine, bool Secret, Option<string> Placeholder, Option<int> MaxLength, int LineCount, bool Invalid) Attributes(AccessText text)
            => (text.Editable, text.ReadOnly, text.MultiLine, text.Secret, text.Placeholder, text.MaxLength, text.LineCount, text.Invalid);

        static (Option<(int Start, int End)> Selection, Option<(int Start, int End)> Marked, CaretAffinity Affinity, Seq<ImeClause> Clauses) Cursor(Accessible spoken)
            => spoken.Text.Map(static text => (text.Selection, text.Marked, text.Affinity, text.Clauses)).IfNone((None, None, CaretAffinity.Leading, []));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file sealed record Projection(HitMap Hits, PaneTree Tree, HashSet<Seq<Key>> Open) {
    private static readonly Seq<Act> s_offered = toSeq(Act.Items).Filter(static act => act.Offered).Strict();
    private static readonly Seq<Act> s_directions = toSeq(Act.Items).Filter(static act => act.Toward.IsSome).Strict();

    private sealed record References(HashMap<Key, Seq<Seq<Key>>> Paths, HashSet<Seq<Key>> Labelled);

    private References Refs => field ??= ReferencesIn(Tree.Layout);

    private static References ReferencesIn(LayoutNode root) {
        Seq<LayoutNode> visible = Visible(root).Strict();
        Seq<(Seq<Key> Source, Key Target)> labels = visible.Choose(static node => node.View.Spoken.LabelledBy.Map(target => (node.Path, target))).Strict();
        HashSet<Key> wanted = toHashSet(labels.Map(static label => label.Target) + visible.Choose(static node => node.View.Spoken.Relations)
            .Bind(static rel => Seq(rel.Controls, rel.DescribedBy, rel.ErrorMessage, rel.ActiveDescendant).Somes() + rel.Owns));
        bool qualified = wanted.Exists(static key => key is Key.Path);
        Seq<(Key Key, Seq<Key> Path)> targets = visible.Bind(node => {
            Option<Key> local = node.Path.Last;
            Option<Key> full = qualified ? Some<Key>(new Key.Path(node.Path)).Filter(path => local != Some(path)) : None;
            return Seq(local, full).Somes().Filter(wanted.Contains).Map(key => (key, node.Path));
        });
        HashMap<Key, Seq<Seq<Key>>> paths = wanted.IsEmpty ? [] : toHashMap(targets.GroupBy(static held => held.Key, static held => held.Path)
            .Select(static group => (group.Key, toSeq(group).Strict())));
        return new(paths, toHashSet(labels.Choose(held => ResolveTarget(paths, held.Source, held.Target).Filter(path => path != held.Source))));
    }

    private static Option<Seq<Key>> ResolveTarget(HashMap<Key, Seq<Seq<Key>>> paths, Seq<Key> source, Key target)
        => paths.Find(target).Bind(matches => matches.Find(path => path.Last != Some(target))
            || Some(matches.AsEnumerable().MaxBy(path => source.AsSpan().CommonPrefixLength(path.AsSpan()))));

    private Option<Key> ResolvedKey(Seq<Key> source, Option<Key> target)
        => target.Bind(key => ResolveTarget(Refs.Paths, source, key).Map(static path => (Key)new Key.Path(path)) || Some(key));

    private static Seq<LayoutNode> Visible(LayoutNode root, bool forSpeech = false) {
        bool Included(LayoutNode node) => node.Visible && (!forSpeech || !IsSecretLayout(node));
        return Included(root) ? toSeq(SuperEnumerable.TraverseDepthFirst(root, node => node.Children.Filter(Included))) : [];
    }

    internal Trampoline<(Seq<AccessibilityNode> Nodes, int Next)> Projected(Seq<LayoutNode> layouts, Option<(PartOwner Owner, HashSet<Seq<Key>> Offers)> owner,
        bool absorbed, Accessible inherited, int start, HashSet<string> superseded = default, Seq<AccessibilityNode> projected = default)
        => Trampoline.More(() => layouts.Head.Match(
            Some: layout => layout.Visible
                ? Described(layout, owner, absorbed, inherited, start, superseded)
                    .Bind(shown => Projected(layouts.Tail, owner, absorbed, inherited, shown.Next, superseded, projected + shown.Nodes))
                : Projected(layouts.Tail, owner, absorbed, inherited, start, superseded, projected),
            None: () => Trampoline.Pure((Nodes: projected, Next: start))));

    private (Accessible Spoken, Seq<Act> Acts) Labeled(LayoutNode layout, bool absorbed, bool secret) {
        View view = layout.View;
        bool plain = !absorbed && view.Behavior.Link.IsNone;
        Accessible linked = !absorbed && view.Behavior.Link.IsSome ? new() { Role = AccessRole.Link } : Accessible.Derived;
        (Accessible description, Seq<Act> acts) = view switch {
            View.Opening { Trigger: var trigger } => (trigger.AnchorRole
                .Map(role => new Accessible { Role = role, Expanded = Open.Contains(layout.Path) }).IfNone(linked), trigger.Acts),
            View.Native => (new Accessible { Role = AccessRole.Group }, []),
            View.Scroll when plain => Tree.ScrollerAt(layout.Path).Map(static scroller => {
                float extent = scroller.Overflow.Max;
                Accessible scroll = new() {
                    Role = AccessRole.ScrollArea,
                    Value = extent > 0f ? Some<AccessValue>(new AccessValue.Ranged(scroller.Value, 0d, extent) { Settable = true }) : None,
                    Range = extent > 0f ? Some(new AccessRange(scroller.Value, 0d, extent) {
                        SmallStep = scroller.Step, LargeStep = scroller.Overflow.Viewport, Settable = true,
                    }) : None,
                    Orientation = scroller.Axis,
                };
                return (scroll, s_directions.Filter(act => act.Toward.Bind(scroller.Navigated)
                    .Exists(value => scroller.Overflow.Clamped(value).CompareTo(scroller.Value) is not 0)));
            }).IfNone((Accessible.Derived, [])),
            View.Text { Content: var content } when plain && !secret
                => (!Refs.Labelled.IsEmpty && layout.Path.Inits.Exists(Refs.Labelled.Contains)
                    ? new Accessible { Role = AccessRole.Text, Value = new AccessValue.Text(content) }
                    : new Accessible { Role = AccessRole.Text, Label = content }, []),
            View.Plotted { Crosshair.IsSome: true } when plain && layout.Preorder.Exists(static mark => mark.View.Key.IsSome && mark.View.Inspectable.IsSome)
                => (new Accessible { Role = AccessRole.Image },
                    s_directions.Filter(act => act.Toward.Exists(bearing => layout.Preorder.Exists(mark =>
                        mark.View.Key.IsSome && mark.View.Inspectable.Exists(figure => figure.Walks(bearing.Along)))))),
            View.Glyph or View.Image when plain && view.Spoken.Label.IsSome => (new Accessible { Role = AccessRole.Image }, []),
            View.Flex or View.Grid or View.List or View.Scroll or View.Layers or View.Fitted or View.Overflowing or View.Plotted
                or View.Mark or View.Text or View.Glyph or View.Image or View.Component => (linked, []),
        };
        Option<AccessRole> root = layout.Path == Tree.Layout.Path
            ? Tree.Tier.Map<Option<AccessRole>>(panel: None, card: None, strip: None, tag: AccessRole.Tooltip, menu: AccessRole.Popover, modal: AccessRole.Dialog, body: None)
            : None;
        Accessible described = view.Spoken.Combine(description with { Role = root | description.Role });
        return ((from chart in described.Chart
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
                 }).IfNone(described), view.Behavior.Menu.IsEmpty ? acts : acts.Add(Act.ShowMenu));
    }

    private static bool Masked(LayoutNode layout, Option<int> part = default)
        => layout is LayoutNode.Text text && text.Typeset.Paragraph.Passage.Faces
            .Exists(face => face.Style.ReplacementCharacter is not '\0' && (part.IsNone || face.Style.Part == part));

    private static bool IsSecretLayout(LayoutNode layout)
        => Masked(layout) || layout.View.Spoken.Text.Exists(static text => text.Secret)
            || layout.View.Behavior.Part.Exists(static part => part is Part.Enter { Rules.Secret: true } or Part.Select { Secret: true });

    private static Option<string> Contents(LayoutNode layout)
        => Accessible.Joined(Visible(layout, forSpeech: true).Choose(static node => node.TextNode).Map(static text => text.Written.Content));

    private Trampoline<(Seq<AccessibilityNode> Nodes, int Next)> Described(LayoutNode layout, Option<(PartOwner Owner, HashSet<Seq<Key>> Offers)> owner,
        bool absorbed, Accessible inherited, int start, HashSet<string> superseded) {
        Option<(PartOwner Owner, HashSet<Seq<Key>> Offers)> here = Hits.PartAt(layout.Path).Map(static held => (Owner: held, Offers: held.Part.Offers(held.Layout)));
        Option<(PartOwner Owner, HashSet<Seq<Key>> Offers)> owning = here || owner;
        Option<PartOwner> control = owning.Filter(held => held.Offers.Contains(layout.Path)).Map(static held => held.Owner);
        Option<Key> native = layout.View.Case<View.Native>().Map(static view => view.Control);
        bool secret = IsSecretLayout(layout);
        (Accessible accessible, Seq<Act> acts) = Labeled(layout, absorbed || here.IsSome, secret);
        Option<(AccessRole Role, SKRect Frame)> shown = accessible.Role.Bind(role => Tree.Frame(layout.Path).Map(frame => (role, frame)));
        Option<(Key Key, Option<string> Text)> caption = (accessible.LabelledBy || inherited.LabelledBy)
            .Bind(label => ResolveTarget(Refs.Paths, layout.Path, label)).Filter(path => path != layout.Path).Bind(Tree.Index.Find)
            .Map(static held => (Key: (Key)new Key.Path(held.Path), Text: Contents(held)));
        Option<string> replacement = caption.Bind(static held => held.Text);
        HashSet<string> replaced = (accessible.Label || inherited.Label)
            .Filter(label => replacement.Exists(text => !string.Equals(text, label, StringComparison.Ordinal)))
            .Map(superseded.TryAdd).IfNone(superseded);
        bool covered = here.IsSome || accessible.Role.Map(static role => role.NamedByContents).IfNone(absorbed);
        Accessible passed = accessible.Role.IsSome ? Accessible.Derived : new Accessible {
            Label = accessible.Label, Help = accessible.Help, Shortcut = accessible.Shortcut, LabelledBy = accessible.LabelledBy,
        }.Combine(inherited);
        int first = shown.IsSome ? start + 1 : start;
        Trampoline<(Seq<AccessibilityNode> Nodes, int Next)> nested = native.IsSome
            ? Trampoline.Pure((Nodes: Seq<AccessibilityNode>(), Next: first))
            : Projected(layout.Children, owning, covered, passed, first, replaced);

        return from result in nested
               let spans = Inline(layout, result.Next)
               let next = result.Next + spans.Count
               let items = Listed(layout, accessible, (result.Nodes + spans).Strict())
               select (Nodes: shown.Map(item => {
                   Option<string> name = accessible.Label
                       || (item.Role.NamedByContents && !(item.Role == AccessRole.Text && accessible.Value.IsSome) ? Contents(layout) : None)
                       || inherited.Label;
                   Option<AccessValue> value = accessible.Value.Filter(_ => !secret).Map(held => held is AccessValue.Ranged range && item.Role != AccessRole.ScrollArea
                       ? range with { Settable = control.Exists(part => part.Enabled && part.Part is Part.Drag drag && drag.CanAssign(new HitTarget(Tree, part, layout.Path))) }
                       : held);
                   (Option<AccessText> text, Option<AccessValidation> validation) = Text(layout, control, accessible, secret);
                   Accessible spoken = accessible with {
                       Label = replacement || name.Filter(label => !superseded.Contains(label)),
                       LabelledBy = caption.Map(static held => held.Key),
                       Help = accessible.Help || inherited.Help,
                       Shortcut = accessible.Shortcut || inherited.Shortcut,
                       Value = value,
                       Text = text,
                       Range = secret ? None : accessible.Range || AccessRange.From(value),
                       Validation = validation,
                       Relations = ResolveRelations(layout.Path, accessible.Relations, control, items.Children),
                       Collection = items.Collection,
                       Grid = item.Role == AccessRole.Grid ? Grid(accessible.Grid, items.Children) : accessible.Grid,
                   };
                   Seq<Act> actions = layout.Style.Phase.Has(StyleState.Disabled) || native.IsSome ? []
                       : (control.Map(part => Offered(part, layout.Path)).IfNone([]) + acts).Distinct().Strict();
                   return Seq(new AccessibilityNode(native.IfNone(() => new Key.Path(layout.Path)), item.Role, spoken, actions, layout.Style.Phase, item.Frame, items.Children) {
                       Path = layout.Path,
                       Clip = Some(Tree.Visible(layout.Path).IfNone(SKRect.Empty)),
                       LogicalOrder = start,
                       IsNative = native.IsSome,
                       NativeControl = native,
                       IsSecret = secret,
                   });
               }).IfNone(items.Children), Next: next);
    }

    private Seq<AccessibilityNode> Inline(LayoutNode layout, int start)
        => layout.TextNode.Map(text => toSeq(text.Typeset.Parts.Keys.Order()).Choose(head =>
            from owner in Hits.PartAt(layout.Path.Add(new Key.Position((uint)head)))
            let span = text.Written.Spans[head]
            let role = span.Role.Exists(static held => held.Is(StyleRole.Link)) ? AccessRole.Link : AccessRole.Button
            let masked = Masked(text, head)
            let label = masked ? None : Some(string.Concat(text.Written.Spans.Skip(head).TakeWhile(held => held.Part == span.Part).Map(static held => held.Text)).Trim())
            select new AccessibilityNode(new Key.Path(owner.Path), role, new Accessible { Role = role, Label = label }, Offered(owner, owner.Path),
                Phase.Of(layout.Style.Phase.Marks.Add(layout.Style.Phase.Tone).Union(span.States)), owner.Bounds, []) {
                Path = owner.Path,
                Clip = Some(Tree.Visible(owner.Path).IfNone(SKRect.Empty)),
                IsSecret = masked,
            }).Map((node, index) => node with { LogicalOrder = start + index }).Strict()).IfNone([]);

    private static (Seq<AccessibilityNode> Children, Option<AccessSet> Collection) Listed(LayoutNode layout, Accessible spoken, Seq<AccessibilityNode> children) {
        Option<View.List> list = layout.View.Case<View.List>();
        bool grouped = spoken.Role.Exists(static role => role.Owns.IsSome && role != AccessRole.Grid && role != AccessRole.Row);
        int count = list.Map(static view => view.Keys.Count).IfNone(children.Count);
        Option<AccessSet> collection = grouped ? Accessible.Merge(spoken.Collection, new AccessSet {
            SetSize = count,
            Virtualized = list.IsSome,
            MultiSelectable = spoken.Role == Some(AccessRole.List) && layout.View.Behavior.Part.Exists(static part => part is Part.Choose { Chosen.IsSome: true }),
        }) : spoken.Collection;
        HashMap<Key, int> positions = list.IsNone ? [] : toHashMap(layout.Members.Zip(layout.Ordinals)
            .Choose(static row => row.First.Path.Last.Map(key => (key, row.Second + 1))));
        return (list.IsNone && !grouped ? children : children.Map((child, index) => {
            Option<Key> key = list.Bind(_ => child.Path.At(layout.Path.Count));
            AccessSet item = new() {
                PositionInSet = key.Bind(positions.Find).IfNone(index + 1),
                SetSize = count,
                VirtualKey = key,
                Virtualized = list.IsSome,
                Selected = child.Selected,
            };
            return child with { Spoken = child.Spoken with { Collection = Accessible.Merge(child.Spoken.Collection, item) } };
        }).Strict(), collection);
    }

    private static (Option<AccessText> Text, Option<AccessValidation> Validation) Text(LayoutNode layout, Option<PartOwner> control, Accessible spoken, bool secret) {
        Option<Part.Enter> entry = control.Bind(static owner => Optional(owner.Part as Part.Enter));
        Option<Part.Select> selectable = control.Bind(static owner => Optional(owner.Part as Part.Select));
        Option<Error> refused = entry.Bind(static enter => enter.Text.Refused);
        bool invalid = layout.Style.Phase.Has(StyleState.Refused) || refused.IsSome;
        Option<AccessValidation> validation = invalid
            ? Accessible.Merge(spoken.Validation, new AccessValidation(Invalid: true) { Message = refused.Map(static error => error.Message) })
            : spoken.Validation;
        int lines = layout.TextNode.Map(static text => int.Max(1, text.Typeset.Lines.Count)).IfNone(1);
        Option<AccessText> text = spoken.Text || entry.Map(static enter => new AccessText {
            Editable = enter.Text.Settable,
            ReadOnly = !enter.Text.Settable,
            MultiLine = enter.Rules.Lines > 1,
            Placeholder = enter.Rules.Placeholder,
            MaxLength = enter.Rules.Length,
        }) || selectable.Map(_ => new AccessText { ReadOnly = true, MultiLine = lines > 1 });
        Option<TextSelection> selection = secret ? None : entry.Bind(static enter => enter.Selection).Bind(static bound => bound.Value)
            || selectable.Bind(static select => select.Selection.Value);
        return (text.Map(held => held with {
            Editable = held.Editable && control.ForAll(static owner => owner.Enabled),
            Secret = secret,
            Invalid = held.Invalid || invalid,
            LineCount = int.Max(held.LineCount, lines),
            Selection = secret ? None : held.Selection || selection.Map(static current => current.Range),
            Marked = secret ? None : held.Marked || selection.Bind(static current => current.Marked),
            Affinity = selection.Map(static current => current.Affinity).IfNone(held.Affinity),
            Clauses = secret ? [] : selection.Map(static current => current.Clauses).IfNone(held.Clauses),
        }), validation);
    }

    private Option<AccessRelations> ResolveRelations(Seq<Key> path, Option<AccessRelations> relations, Option<PartOwner> control, Seq<AccessibilityNode> children) {
        Option<Key> active = ResolvedKey(path, relations.Bind(static rel => rel.ActiveDescendant))
            || control.Bind(static owner => owner.Part is Part.Choose choose ? choose.Led(owner.Layout).Map<Key>(static lead => new Key.Path(lead)) : None)
            || children.Find(static child => child.Selected).Map(static child => child.FullPath);
        return relations.Map(rel => rel with {
            Controls = ResolvedKey(path, rel.Controls),
            DescribedBy = ResolvedKey(path, rel.DescribedBy),
            ErrorMessage = ResolvedKey(path, rel.ErrorMessage),
            ActiveDescendant = active,
            Owns = rel.Owns.Choose(key => ResolvedKey(path, Some(key))).Strict(),
        }) || active.Map(static key => new AccessRelations { ActiveDescendant = key });
    }

    private static Option<AccessGrid> Grid(Option<AccessGrid> existing, Seq<AccessibilityNode> children) {
        Seq<AccessibilityNode> rows = children.Filter(static child => child.Role == AccessRole.Row).Strict();
        int columns = rows.Map(static row => row.Children.Sum(static cell => cell.Spoken.Grid.Map(static grid => grid.ColumnSpan).IfNone(1))).Max(0);
        return Accessible.Merge(existing, new AccessGrid {
            RowCount = rows.IsEmpty ? None : Some(rows.Count),
            ColumnCount = columns > 0 ? Some(columns) : None,
        });
    }

    private Seq<Act> Offered(PartOwner owner, Seq<Key> path) {
        HitTarget target = new(Tree, owner, path);
        return owner.Enabled ? s_offered.Filter(act => owner.Part.CanPerform(act, target)).Strict() : [];
    }
}
