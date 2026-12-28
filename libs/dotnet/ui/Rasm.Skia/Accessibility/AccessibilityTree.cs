using System.ComponentModel;
using System.Globalization;
using System.Runtime.CompilerServices;
using Rasm.Editing;
using Rasm.Editing.Quantities;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Figures;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Typography;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Accessibility;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class AccessibilityProjection(PaneTree tree, HashSet<Seq<Key>> open) {
    private sealed record References(HashMap<Key, Seq<(LayoutNode Layout, bool Secret)>> Nodes, HashMap<Seq<Key>, bool> Targets);

    private sealed record Scope(Option<(InteractionOwner Owner, HashSet<Seq<Key>> Offers)> Owner, Seq<HashSet<Seq<Key>>> SelectionTargets,
        bool Absorbed, bool Secret, AccessibilityProperties Inherited, Seq<InputAction> InheritedActs, Seq<(Key Command, string Name)> InheritedNames,
        HashSet<string> Superseded, HashMap<Seq<Key>, AccessibilityGrid> Cells, Option<bool> Listed);

    private static readonly Seq<InputAction> s_offered = toSeq(InputAction.Items).Filter(static act => act.Offered || act == InputAction.SelectAll).Strict();
    private static readonly Seq<InputAction> s_directions = toSeq(InputAction.Items).Filter(static act => act.Toward.IsSome).Strict();

    private References Refs => field ??= ReferencesIn(tree.Content);

    internal Seq<AccessibilityNode> Project()
        => Projected([tree.Content], new Scope(None, [], Absorbed: false, Secret: false, AccessibilityProperties.Empty, [], [], [], [], None), []).Run();

    // --- [REFERENCES]

    private static References ReferencesIn(LayoutNode root) {
        Seq<(LayoutNode Layout, bool Secret)> visible = toSeq(SuperEnumerable.TraverseDepthFirst((Layout: root, Secret: DeclaredSecret(root)),
            static entry => entry.Layout.Children.Filter(static child => child.Visible).Map(child => (child, entry.Secret || DeclaredSecret(child))))).Strict();
        Seq<(Seq<Key> Source, Key Target, bool Label)> links = visible.Bind(static entry => {
            LayoutNode node = entry.Layout;
            AccessibilityProperties stated = node.View.Accessibility;
            return ReferenceEquals(stated, AccessibilityProperties.Empty) ? []
                : stated.LabelledBy.Map(key => (Source: node.Path, Target: key, Label: true)).ToSeq()
                    + (stated.Linked + stated.ActiveDescendant.ToSeq()).Map(key => (Source: node.Path, Target: key, Label: false));
        }).Strict();
        HashSet<Key> wanted = toHashSet(links.Map(static pair => pair.Target));
        bool qualified = wanted.Exists(static key => key is Key.Path);
        HashMap<Key, Seq<(LayoutNode Layout, bool Secret)>> nodes = wanted.IsEmpty ? [] : toHashMap(visible.Bind(entry =>
            Seq(entry.Layout.Path.Last, ReferenceEquals(entry.Layout, root) ? root.Path.Head : None,
                qualified ? Some<Key>(new Key.Path(entry.Layout.Path)) : None,
                qualified && root.Path.Count > 1 ? Some<Key>(new Key.Path(root.Path.Take(1) + entry.Layout.Path.Skip(root.Path.Count))) : None).Somes().Distinct().Filter(wanted.Contains)
                .Map(key => (Key: key, Target: entry))).GroupBy(static held => held.Key, static held => held.Target)
            .Select(static group => (group.Key, toSeq(group).Strict())));
        return new(nodes, toHashMap(links.Choose(link => ResolveTarget(nodes, link.Source, link.Target).Map(held => (held.Layout.Path, link.Label)))
            .GroupBy(static target => target.Path, static target => target.Label).Select(static group => (group.Key, group.Any(static label => label)))));
    }

    private static Option<(LayoutNode Layout, bool Secret)> ResolveTarget(HashMap<Key, Seq<(LayoutNode Layout, bool Secret)>> nodes, Seq<Key> source, Key target)
        => nodes.Find(target).Bind(matches => matches.Filter(entry => entry.Layout.Path != source)
            .MinItemsBy(entry => (entry.Layout.Path.Last == Some(target), -source.AsSpan().CommonPrefixLength(entry.Layout.Path.AsSpan())))
            .TrySingle(zero: false, one: true, many: false, static (unique, entry) => unique ? Some(entry) : None));

    private AccessibilityProperties Related(
        Seq<Key> path, AccessibilityRole role, AccessibilityProperties described, Option<InteractionOwner> here, Seq<AccessibilityNode> children) {
        Seq<AccessibilityNode> members = role.IsCollection ? AccessibilityNode.CollectOwned(role, children) : children;
        Option<Seq<Key>> lead = here.Bind(static owner => owner.Layout.Lead);
        return described with {
            Controls = Resolve(described.Controls),
            DescribedBy = Resolve(described.DescribedBy),
            ErrorMessage = Resolve(described.ErrorMessage),
            ActiveDescendant = Resolve(described.ActiveDescendant)
                || (role.Composite || lead.IsSome ? members.Find(static child => child.Focusable && child.Phase.Has(StyleState.Focused))
                    || lead.Bind(wanted => members.Find(child => child.Path.StartsWith(wanted)))
                    || members.Find(static child => child.Selected) : None).Map(static child => child.FullPath),
            Owns = described.Owns.Choose(key => Resolve(Some(key))).Distinct().Strict(),
        };
        Option<Key> Resolve(Option<Key> target) => target.Bind(key => ResolveTarget(Refs.Nodes, path, key).Map(static entry => (Key)new Key.Path(entry.Layout.Path)));
    }

    // --- [NODES]

    private Trampoline<Seq<AccessibilityNode>> Projected(Seq<LayoutNode> layouts, Scope scope, Seq<AccessibilityNode> projected, int index = 0)
        => index >= layouts.Count
            ? Trampoline.Pure(projected)
            : Trampoline.More(() => layouts[index] is { Visible: true } layout
                ? Described(layout, scope).Bind(shown => Projected(layouts, scope, shown.Fold(projected, static (held, node) => held.Add(node)), index + 1))
                : Projected(layouts, scope, projected, index + 1));

    private Trampoline<Seq<AccessibilityNode>> Described(LayoutNode layout, Scope scope) {
        Option<InteractionOwner> here = from part in layout.View.Behavior.Interaction
                                        from bounds in tree.Frame(layout.Path)
                                        select new InteractionOwner(layout.Path, layout, part, bounds);
        Option<(InteractionOwner Owner, HashSet<Seq<Key>> Offers)> declared = here.Map(static owner => (Owner: owner, Offers: owner.Interaction.Offers(owner.Layout)));
        Option<(InteractionOwner Owner, HashSet<Seq<Key>> Offers)> owning = declared || scope.Owner;
        Seq<HashSet<Seq<Key>>> selectionTargets = declared
            .Filter(static held => held.Owner.Enabled && held.Owner.Interaction is Interaction.Choose choose && choose.Chosen.Exists(static bound => bound.Settable))
            .Map(static held => held.Offers.Remove(held.Owner.Path)).ToSeq() + scope.SelectionTargets;
        Option<InteractionOwner> control = owning.Filter(held => held.Offers.Contains(layout.Path)).Map(static held => held.Owner);
        Option<Key> native = layout.View.Case<View.Native>().Map(static view => view.Control);
        Option<LayoutNode> collapsedFace = layout.View is View.Opening { Trigger: Trigger.Press } && layout.Children is [var face]
            && face.Visible && !face.HasTrait(NodeTrait.Watching) && !face.HasTrait(NodeTrait.Opening) && !face.HasTrait(NodeTrait.Hosting)
            && !Refs.Targets.ContainsKey(face.Path)
            && face.View.Accessibility.Role.Exists(static role => role == AccessibilityRole.PopUpButton || role == AccessibilityRole.MenuButton || role == AccessibilityRole.Button)
            ? Some(face) : None;
        Option<bool> referenced = Refs.Targets.Find(layout.Path);
        bool labelled = referenced.IfNone(noneValue: false);
        bool protectedContent = scope.Secret || DeclaredSecret(layout) || collapsedFace.Exists(DeclaredSecret);
        bool secret = protectedContent || Masked(layout) || collapsedFace.Exists(static face => Masked(face));
        Option<bool> listed = layout.View is View.Opening && layout.Preorder.Exists(static held => held.View.Behavior.Interaction.Exists(static part => part is Interaction.Enter))
            ? Some(open.Contains(layout.Path)) : scope.Listed;
        (AccessibilityProperties own, Seq<InputAction> acts) = Labeled(layout, scope.Absorbed && referenced.IsNone, protectedContent, listed);
        AccessibilityProperties described = collapsedFace.Map(child => own.Combine(child.View.Accessibility) with {
            Role = child.View.Accessibility.Role == Some(AccessibilityRole.MenuButton) ? child.View.Accessibility.Role : own.Role,
        }).IfNone(own);
        ViewPhase phase = collapsedFace.Map(child => ViewPhase.Of(
            layout.Style.Phase.Marks.TryAdd(layout.Style.Phase.Tone).Union(child.Style.Phase.Marks).TryAdd(child.Style.Phase.Tone)))
            .IfNone(layout.Style.Phase);
        AccessibilityProperties merged = described.Combine(scope.Inherited);
        Option<AccessibilityGrid> metadata = AccessibilityProperties.Merged(merged.Grid,
            scope.Cells.Find(layout.Path).Filter(_ => described.Role != Some(AccessibilityRole.Row) && described.Role != Some(AccessibilityRole.TreeItem)));
        Option<AccessibilityRole> gridCell = metadata.Exists(static grid => grid.ColumnIndex.IsSome) && layout.View.Accessibility.Role.IsNone
            && (described.Role == Some(AccessibilityRole.Text) || (described.Role.IsNone && !protectedContent && Contents(layout).IsSome)) ? Some(AccessibilityRole.GridCell) : None;
        Option<AccessibilityRole> semanticRole = gridCell || described.Role || (labelled ? Some(AccessibilityRole.Text)
            : referenced.IsSome || (merged.Live.IsSome && layout.Children.Count is not 1) ? Some(AccessibilityRole.Group) : None);
        Option<(AccessibilityRole Role, SKRect Frame)> shown = semanticRole.Bind(held => (here.Map(static owner => owner.Bounds) || tree.Frame(layout.Path)).Map(frame => (held, frame)));
        Option<(Key Key, Option<string> Text)> caption = merged.LabelledBy.Bind(label => ResolveTarget(Refs.Nodes, layout.Path, label))
            .Map(static held => (Key: (Key)new Key.Path(held.Layout.Path), Text: held.Secret ? None
                : held.Layout.View.Accessibility.Label || (Masked(held.Layout) ? None : held.Layout.View.Accessibility.Value) || Contents(held.Layout)));
        Option<string> replacement = caption.Bind(static held => held.Text);
        HashSet<string> replaced = merged.Label.Filter(label => replacement.Exists(text => !string.Equals(text, label, StringComparison.Ordinal)))
            .Map(scope.Superseded.TryAdd).IfNone(scope.Superseded);
        bool covered = here.IsSome || semanticRole.Map(static held => held.NamedByContents).IfNone(scope.Absorbed);
        bool canAct = native.IsNone && !phase.Has(StyleState.Disabled);
        Seq<InputAction> ownActions = canAct ? control.Map(part => Offered(part, layout.Path, secret)).IfNone([]) + acts : [];
        Seq<InputAction> childActs = !canAct || (shown.IsSome && !ownActions.IsEmpty) ? [] : shown.IsSome ? scope.InheritedActs
            : scope.InheritedActs + (layout.Children.Count is 1 ? acts : acts.Filter(static act => act == InputAction.ShowMenu));
        Seq<(Key Command, string Name)> ownNames = canAct ? CommandState.Named(layout.View.Behavior.Menu).Map(static command => (command.Key, command.Name)).Strict() : [];
        Seq<(Key Command, string Name)> names = ownNames.IsEmpty ? scope.InheritedNames : ownNames;
        AccessibilityProperties passed = shown.IsSome ? AccessibilityProperties.Empty
            : layout.Children.Count is 1 ? merged
            : new() { Label = merged.Label, Help = merged.Help, Refused = merged.Refused, Shortcut = merged.Shortcut, LabelledBy = merged.LabelledBy, Live = merged.Live };
        bool row = semanticRole.Exists(role => role.IsGridRow(metadata));
        bool gridContainer = semanticRole == Some(AccessibilityRole.Grid) || metadata.Exists(static grid => grid.IsContainer);
        HashMap<Seq<Key>, AccessibilityGrid> cells = layout.View is View.Grid arranged && (gridContainer || row)
            && layout.Members.Exists(static member => member.View.Accessibility.Grid.ForAll(static grid => grid.RowIndex.IsNone || grid.ColumnIndex.IsNone))
            ? toHashMap(from placed in Lattice.Of(layout, arranged).Cells
                        where placed.Layout.View.Accessibility.Grid.ForAll(static grid => grid.RowIndex.IsNone || grid.ColumnIndex.IsNone)
                        select (placed.Layout.Path, new AccessibilityGrid {
                            RowIndex = metadata.Bind(static grid => grid.RowIndex) || (gridContainer ? Some(placed.Line) : None),
                            ColumnIndex = placed.Track, RowSpan = placed.Down, ColumnSpan = placed.Across,
                        })) : [];
        Trampoline<Seq<AccessibilityNode>> nested = native.IsSome ? Trampoline.Pure(Seq<AccessibilityNode>())
            : Projected(collapsedFace.Map(static child => child.Children).IfNone(layout.Children),
                new Scope(owning, selectionTargets, covered, protectedContent, passed, childActs,
                    !canAct || (shown.IsSome && !ownActions.IsEmpty) ? [] : names, replaced, cells, listed), []);

        return from result in nested
               let items = Listed(layout, shown.IsSome ? merged : described, here, (result + Inline(layout, protectedContent)).Strict())
               select shown.Map(item => {
                   Option<string> name = replacement || described.Label
                       || (item.Role.NamedByContents && !protectedContent ? Contents(layout) : None) || scope.Inherited.Label;
                   bool title = labelled && item.Role == AccessibilityRole.Text && !secret;
                   (AccessibilityProperties text, bool navigable) = Text(layout, phase, control, items.Properties, secret);
                   bool writable = native.IsNone && !phase.Has(StyleState.Disabled)
                       && (item.Role == AccessibilityRole.ScrollArea ? layout.View is View.Scroll && tree.ScrollerAt(layout.Path).Exists(static scroller => scroller.Overflow.Max > 0f)
                           : control.Exists(part => part.Enabled && part.Interaction is Interaction.Drag drag
                               && drag.On(new HitTarget(tree, part, layout.Path)).Exists(static held => held.CanAssign)));
                   (Seq<AccessibilityNode> children, Option<AccessibilityGrid> grid) = gridContainer ? Grid(metadata, items.Children)
                       : (row ? Indexed(items.Children, PhysicalAxis.Horizontal, metadata.Bind(static held => held.RowIndex)) : items.Children, metadata);
                   Seq<InputAction> actions = ownActions.IsEmpty ? [] : (ownActions + scope.InheritedActs).Distinct().Strict();
                   AccessibilityNode node = new(native.IfNone(() => new Key.Path(layout.Path)), Related(layout.Path, item.Role, text, here, children) with {
                       Role = item.Role,
                       Label = title ? None : name.Filter(label => !scope.Superseded.Contains(label)),
                       LabelledBy = caption.Map(static held => held.Key),
                       Value = secret ? None : (item.Role.Toggleable ? described.Value : text.Value) || (title ? name : None),
                       Range = secret ? None : text.Range.Map(held => held with { Settable = writable }),
                       Grid = grid,
                   }, actions, phase, item.Frame, children) {
                       Path = layout.Path,
                       Clip = Some(tree.Visible(layout.Path).IfNone(SKRect.Empty)),
                       NativeControl = native,
                       NamedActions = ownActions.IsEmpty ? [] : names,
                       HasText = navigable,
                       CanSelect = canAct && item.Role.Selectable && selectionTargets.Exists(targets => targets.Contains(layout.Path)),
                   };
                   return Seq(children is [var only] && node.Role == AccessibilityRole.Group && only.Role == AccessibilityRole.Group && referenced.IsNone && here.IsNone
                       && node.Properties.Label.IsSome && node.Properties.Label == only.Properties.Label
                       ? only with {
                           Properties = only.Properties.Combine(node.Properties),
                           Actions = (only.Actions + node.Actions).Distinct().Strict(),
                           NamedActions = only.NamedActions + node.NamedActions,
                       } : node);
               }).IfNone(items.Children);
    }

    private Seq<AccessibilityNode> Inline(LayoutNode layout, bool secret)
        => layout.TextNode.Map(text => toSeq(text.Typeset.Groups.Keys.Order()).Choose(head =>
            from owner in tree.InteractionAt(layout.Path.Add(new Key.Position((uint)head)))
            let span = text.Written.Spans[head]
            let role = span.Role.Exists(static held => held.Is(StyleRole.Link)) ? AccessibilityRole.Link : AccessibilityRole.Button
            let masked = secret || Masked(text, head)
            let phase = ViewPhase.Of(layout.Style.Phase.Marks.Remove(StyleState.Focused).TryAdd(layout.Style.Phase.Tone)
                .Union(span.States).Union(tree.Pass.Live.Find(owner.Path).IfNone([])))
            let label = masked ? None : Optional(string.Concat(text.Written.Spans.Skip(head).TakeWhile(held => held.Interaction == span.Interaction).Map(static held => held.Text)).TrimOrNullify())
            select new AccessibilityNode(new Key.Path(owner.Path), new() { Role = role, Label = label, Secret = masked },
                phase.Has(StyleState.Disabled) ? [] : Offered(owner, owner.Path, masked), phase, owner.Bounds, []) {
                Path = owner.Path,
                Clip = Some(tree.Visible(owner.Path).IfNone(SKRect.Empty)),
            }).Strict()).IfNone([]);

    private Seq<InputAction> Offered(InteractionOwner owner, Seq<Key> path, bool secret) {
        HitTarget target = new(tree, owner, path);
        return owner.Enabled ? s_offered.Filter(act => (!secret || (act != InputAction.Copy && act != InputAction.Cut && act != InputAction.SelectAll))
            && owner.Interaction.CanPerform(act, target)).Strict() : [];
    }

    // --- [DESCRIPTIONS]

    private (AccessibilityProperties Own, Seq<InputAction> Acts) Labeled(LayoutNode layout, bool absorbed, bool secret, Option<bool> listed) {
        View view = layout.View;
        bool expanded = open.Contains(layout.Path);
        Option<AccessibilityRole> interaction = view.Behavior.Link.Map(static _ => AccessibilityRole.Link) || view.Behavior.Interaction.Bind(part => part switch {
            Interaction.Enter when listed.IsSome => Some(AccessibilityRole.ComboBox),
            Interaction.Enter or Interaction.Chord => Some(AccessibilityRole.TextBox),
            Interaction.Select => Some(AccessibilityRole.Text),
            Interaction.Press or Interaction.Browse => Some(AccessibilityRole.Button),
            Interaction.Choose or Interaction.Drag or Interaction.Navigate or Interaction.Trace => None,
        });
        (AccessibilityProperties description, Seq<InputAction> acts) = view switch {
            View.Opening opening when new OpenedView(layout, opening).IsSubmenu => (new() { Expanded = expanded }, opening.Trigger.Acts
                + (expanded ? Seq(InputAction.Left, InputAction.Right) : Seq(tree.Layout.Cascade.Theme.Host.Format.Culture.TextInfo.IsRightToLeft ? InputAction.Left : InputAction.Right))),
            View.Opening { Trigger: var trigger } when listed.IsSome => (AccessibilityProperties.Empty, trigger.Acts),
            View.Opening { Trigger: var trigger }
                => (trigger.AnchorRole.Map(role => new AccessibilityProperties { Role = role, Expanded = expanded }).IfNone(AccessibilityProperties.Empty), trigger.Acts),
            View.Native => (new() { Role = AccessibilityRole.Group }, []),
            View.Scroll => tree.ScrollerAt(layout.Path).Map(scroller => {
                float extent = scroller.Overflow.Max;
                AccessibilityProperties scroll = new() {
                    Role = AccessibilityRole.ScrollArea,
                    Range = extent > 0f && view.Accessibility.Role.ForAll(static role => role == AccessibilityRole.ScrollArea)
                        ? Some(new AccessibilityRange(scroller.Value, 0d, extent) { SmallStep = scroller.Step, LargeStep = scroller.Overflow.Viewport }) : None,
                    Orientation = scroller.Axis,
                };
                return (scroll, s_directions.Filter(act => act.Toward.Bind(scroller.Navigated)
                    .Exists(value => scroller.Overflow.Clamped(value).CompareTo(scroller.Value) is not 0)));
            }).IfNone((AccessibilityProperties.Empty, [])),
            View.Text when !absorbed && !secret => (new() { Role = interaction || Some(AccessibilityRole.Text) }, []),
            View.Plotted { Crosshair.IsSome: true } when !absorbed => layout.Preorder.Choose(static mark => mark.View.Key.IsSome ? mark.View.Inspectable : None).Strict() switch {
                [] => (AccessibilityProperties.Empty, Seq<InputAction>()),
                var inspectable => (new() { Role = AccessibilityRole.Image },
                    s_directions.Filter(act => act.Toward.Exists(bearing => inspectable.Exists(figure => figure.Walks(bearing.Along))))),
            },
            View.Glyph or View.Image or View.Canvas when !absorbed && view.Accessibility.Label.IsSome => (new() { Role = AccessibilityRole.Image }, []),
            View.Flex or View.Grid or View.List or View.Scroll or View.Layers or View.Arranged or View.Fitted or View.Overflowing or View.Plotted
                or View.Mark or View.Text or View.Glyph or View.Image or View.Canvas or View.Component => (AccessibilityProperties.Empty, []),
        };
        Option<AccessibilityRole> root = layout.Path == tree.Content.Path
            ? tree.Tier.Map<Option<AccessibilityRole>>(panel: None, card: None, strip: None, tag: AccessibilityRole.Tooltip,
                menu: AccessibilityRole.Popover, modal: AccessibilityRole.Dialog, body: None)
            : None;
        AccessibilityProperties described = view.Accessibility.Combine((root || description.Role || interaction) switch {
            var role when role == Some(AccessibilityRole.ComboBox) => description with { Role = role, Expanded = listed },
            var role when role == description.Role => description,
            var role => description with { Role = role },
        });
        return (described.Role.Exists(static role => role == AccessibilityRole.Slider || role == AccessibilityRole.Handle) && described.Range.IsNone
                ? (from plotted in tree.Index.Find(layout.Path.Init).Bind(static parent => parent.View.Case<View.Plotted>())
                   from placed in Layouts.Segments(plotted.Views.Map(static held => held.View)).Zip(plotted.Views).Find(pair => Some(pair.First.Segment) == layout.Path.Last)
                   let at = placed.Second.At
                   select described with {
                       Value = described.Value || Some(plotted.Plane.Spoken(at, tree.Layout.Cascade.Theme.Host.Format)),
                       Range = plotted.Plane.Dimensions is [var only] ? Some(new AccessibilityRange(only.Along.Of(at), only.Axis.Domain.Low, only.Axis.Domain.High)) : None,
                       Orientation = described.Orientation || (plotted.Plane.Dimensions is [var track] ? Some(track.Along) : None),
                   }).IfNone(described)
                : described.Chart.IsSome ? described with { Chart = described.Chart.Map(chart => chart with { Gridlines = Gridlines(layout) }) } : described,
            view.Behavior.Menu.IsEmpty ? acts : acts.Add(InputAction.ShowMenu));
    }

    private static HashMap<PhysicalAxis, Seq<float>> Gridlines(LayoutNode layout)
        => toHashMap((from member in layout.Children
                      where member.Path.Last == Some(Slots.Grid)
                      from mark in member.Children
                      from grid in mark.View.Traced.Bind(static figure => figure is Figure.Grid { Major: true } held ? Some(held) : None).ToSeq()
                      from tick in grid.Ticks.IfNone([])
                      where tick.Major
                      select (grid.Along, tick.Value)).GroupBy(static line => line.Along, static line => line.Value)
            .Select(static lines => (lines.Key, toSeq(lines.Distinct()).Strict())));

    private static (AccessibilityProperties Properties, bool Navigable) Text(LayoutNode layout, ViewPhase phase, Option<InteractionOwner> control, AccessibilityProperties stated, bool secret) {
        Option<Interaction.Enter> entry = control.Bind(static owner => owner.Interaction is Interaction.Enter enter ? Some(enter) : None);
        Option<Interaction.Select> selectable = control.Bind(static owner => owner.Interaction is Interaction.Select select ? Some(select) : None);
        bool navigable = entry.IsSome || selectable.IsSome || stated.Selection.IsSome;
        Option<string> content = entry.Bind(static enter => enter.Text.Value) || layout.TextNode.Map(static written => written.Written.Content);
        Option<TextSelection> selection = content.Bind(text => selectable.Bind(select => select.Share(text))
            || entry.Bind(static enter => enter.Selection).Bind(static bound => bound.Value).Filter(held => string.Equals(held.Text, text, StringComparison.Ordinal)));
        Option<Error> refused = stated.Refused || entry.Bind(static enter => enter.Text.Refused);
        return (stated with {
            Value = secret ? None : stated.Value || content.Filter(_ => navigable),
            Refused = secret ? refused.Map(static _ => Errors.None) : refused,
            Placeholder = stated.Placeholder || entry.Bind(static enter => enter.Rules.Placeholder),
            MultiLine = stated.MultiLine || entry.Exists(static enter => enter.Rules.Lines > 1) || (selectable.IsSome && layout.TextNode.Exists(static written => written.Typeset.Lines.Count > 1)),
            ReadOnly = stated.ReadOnly || (navigable && layout.View is not View.Native && (phase.Has(StyleState.Disabled) || !entry.Exists(static enter => enter.Text.Settable))),
            Secret = secret,
            Selection = secret ? None : selectable.IsSome ? selection : selection || stated.Selection,
        }, navigable);
    }

    private static bool Masked(LayoutNode layout, Option<int> part = default)
        => layout is LayoutNode.Text text && text.Typeset.Runs.Exists(run => run.TextStyle.Exists(static style => style.Masks) && (part.IsNone || run.Group == part));

    private static bool DeclaredSecret(LayoutNode layout)
        => layout.View.Accessibility.Secret
            || layout.View.Behavior.Interaction.Exists(static part => part is Interaction.Enter { Rules.Secret: true } or Interaction.Select { Secret: true });

    private static Option<string> Contents(LayoutNode layout) {
        Seq<LayoutNode> visible = DeclaredSecret(layout) ? [] : toSeq(SuperEnumerable.TraverseDepthFirst(layout, static parent =>
            parent.Children.Filter(static child => child.Visible && !DeclaredSecret(child) && child.View.Behavior.Interaction.IsNone))).Strict();
        return AccessibilityProperties.Joined(visible.Choose(static node => node.TextNode).Map(static text => Masked(text)
                ? string.Concat(text.Typeset.Runs.Filter(static run => !run.TextStyle.Exists(static style => style.Masks)).Map(static run => run.Text))
                : text.Written.Content))
            || AccessibilityProperties.Joined(visible.Filter(static node => node.View is View.Glyph or View.Image or View.Canvas)
                .Choose(static node => node.View.Accessibility.Label));
    }

    // --- [COLLECTIONS]

    private static (Seq<AccessibilityNode> Children, AccessibilityProperties Properties) Listed(
        LayoutNode layout, AccessibilityProperties described, Option<InteractionOwner> here, Seq<AccessibilityNode> children) {
        Option<int> size = layout.View.Case<View.List>().Map(static list => list.Keys.Count);
        HashMap<Key, int> positions = size.IsNone ? [] : toHashMap(layout.Members.Zip(layout.Ordinals)
            .Choose(static row => row.First.Path.Last.Map(key => (Key: key, Position: row.Second + 1))).DistinctBy(static entry => entry.Key));
        Seq<AccessibilityNode> realized = positions.IsEmpty ? children : children.Map(child =>
            (from key in child.Path.At(layout.Path.Count)
             from position in positions.Find(key)
             select (child.Role == AccessibilityRole.GridCell ? child : Numbered(child, position, size)) with { Virtualized = true }).IfNone(child)).Strict();
        return described.Role.Filter(static role => role.IsCollection).Map(role => {
            Seq<AccessibilityNode> owned = AccessibilityNode.CollectOwned(role, realized).Strict();
            Option<Interaction.Choose> choose = here.Bind(static owner => owner.Interaction is Interaction.Choose choice ? Some(choice) : None);
            int count = (size.ToSeq() + choose.Map(static part => part.Keys.Count).ToSeq() + owned.Choose(static item => item.Properties.SetSize)).Max(owned.Count);
            Option<Selection> selected = choose.Bind(static part => part.Chosen).Bind(static bound => bound.Value);
            Seq<AccessibilityNode> numbered = size.IsSome || owned.IsEmpty || role == AccessibilityRole.Grid || owned.Exists(static child => child.Virtualized) ? realized
                : Number(realized, 0, child => child.OwnedBy(role), (child, index) => (Numbered(child, index + 1, count), index + 1)).Nodes;
            return (numbered, described with {
                SetSize = described.SetSize || Some(count),
                MultiSelectable = selected.Map(static selection => selection is Selection.Many).IfNone(described.MultiSelectable),
                SelectedCount = selected.Map(static selection => selection.Ordered.Distinct().Count) || described.SelectedCount,
            });
        }).IfNone((realized, described));

        static AccessibilityNode Numbered(AccessibilityNode child, int position, Option<int> size)
            => child with {
                Properties = child.Properties with { PositionInSet = child.Properties.PositionInSet || Some(position), SetSize = child.Properties.SetSize || size },
            };
    }

    private static Seq<AccessibilityNode> Indexed(Seq<AccessibilityNode> children, PhysicalAxis along, Option<int> enclosingRow = default)
        => Number(children, 0, child => along == PhysicalAxis.Vertical ? child.GridRow : child.OwnedBy(AccessibilityRole.Row), (child, offset) => {
            AccessibilityGrid grid = child.Properties.Grid.IfNone(static () => new AccessibilityGrid());
            int index = grid.Index(along).IfNone(offset);
            AccessibilityGrid positioned = along == PhysicalAxis.Vertical ? grid with { RowIndex = index } : grid with { RowIndex = grid.RowIndex || enclosingRow, ColumnIndex = index };
            return (grid == positioned ? child : child with {
                Properties = child.Properties with { Grid = positioned },
                Children = along == PhysicalAxis.Vertical ? Indexed(child.Children, PhysicalAxis.Horizontal, index) : child.Children,
            }, positioned.End(along).Filter(end => end > offset).IfNone(offset));
        }).Nodes;

    private static (Seq<AccessibilityNode> Children, Option<AccessibilityGrid> Grid) Grid(Option<AccessibilityGrid> existing, Seq<AccessibilityNode> children) {
        Seq<AccessibilityNode> indexed = AccessibilityNode.CollectOwned(AccessibilityRole.Grid, children).Exists(static item => item.Virtualized) ? children : Indexed(children, PhysicalAxis.Vertical);
        Seq<AccessibilityNode> members = AccessibilityNode.CollectOwned(AccessibilityRole.Grid, indexed).Strict();
        Seq<AccessibilityNode> rows = members.Filter(static item => item.GridRow);
        Seq<AccessibilityNode> cells = members.Bind(static item => item.GridRow ? item.GridCells : Seq(item));
        int rowCount = int.Max(rows.Count, Extent(cells + rows, PhysicalAxis.Vertical));
        int columnCount = Extent(cells, PhysicalAxis.Horizontal);
        return (indexed, AccessibilityProperties.Merged(existing, new AccessibilityGrid {
            RowCount = rowCount > 0 ? Some(rowCount) : None,
            ColumnCount = columnCount > 0 ? Some(columnCount) : None,
        }));

        static int Extent(Seq<AccessibilityNode> nodes, PhysicalAxis along)
            => nodes.Choose(node => node.Properties.Grid.Bind(grid => grid.End(along))).Max(0);
    }

    private static (Seq<AccessibilityNode> Nodes, int Next) Number(Seq<AccessibilityNode> nodes, int start, Func<AccessibilityNode, bool> matches,
        Func<AccessibilityNode, int, (AccessibilityNode Node, int Next)> place)
        => nodes.Fold((Nodes: Seq<AccessibilityNode>(), Next: start), (acc, child) => {
            (AccessibilityNode node, int next) = matches(child) ? place(child, acc.Next)
                : child.CollectionWrapper
                    ? Number(child.Children, acc.Next, matches, place) switch { var inner => (child with { Children = inner.Nodes }, inner.Next) }
                    : (child, acc.Next);
            return (acc.Nodes.Add(node), next);
        });
}

public sealed record AccessibilityTree(Seq<AccessibilityNode> Roots, QuantityFormat Format) {
    private sealed record Index(Seq<AccessibilityNode> Nodes, Lazy<HashMap<Key, AccessibilityNode>> ByPath, Lazy<ILookup<Key, AccessibilityNode>> ByKey,
        Lazy<HashMap<Key, AccessibilityNode>> Parents, Lazy<HashMap<Key, Seq<AccessibilityNode>>> Titles);

    private static readonly ConditionalWeakTable<AccessibilityTree, Index> s_indexes = [];
    private Seq<Key> Content { get; init; }

    public static AccessibilityTree Empty { get; } = new([], new QuantityFormat(CultureInfo.InvariantCulture));

    internal static AccessibilityTree Of(HitMap map, PaneTree tree, HashSet<Seq<Key>> open)
        => new(map.Inert(tree.Pane) ? [] : new AccessibilityProjection(tree, open).Project(),
            tree.Layout.Cascade.Theme.Host.Format) { Content = tree.Content.Path };

    public Seq<AccessibilityNode> Flattened => Indexed.Nodes;

    public Option<AccessibilityNode> Find(Key key)
        => FindByPath(key) || (Content.Count > 1 && key.Within(Content[0])
            ? FindByPath(new Key.Path(key is Key.Path path ? Content + path.Segments.Tail : Content)) : None) || Optional(Indexed.ByKey.Value[key].TrySingle());

    public Option<AccessibilityNode> FindByPath(Key fullPath) => Indexed.ByPath.Value.Find(fullPath);

    public Option<AccessibilityNode> ParentOf(Key key) => Find(key).Bind(node => Indexed.Parents.Value.Find(node.FullPath));

    public Seq<AccessibilityNode> Ancestors(Key key)
        => Find(key).Map(start => toSeq(LanguageExt.List.unfold((At: start.FullPath, Seen: HashSet(start.FullPath)),
            state => Indexed.Parents.Value.Find(state.At)
                .Filter(parent => !state.Seen.Contains(parent.FullPath))
                .Map(parent => (parent, (parent.FullPath, state.Seen.TryAdd(parent.FullPath)))))).Strict()).IfNone([]);

    public Option<AccessibilityNode> SelectionOwner(Key key)
        => Find(key).Bind(item => Ancestors(item.FullPath).Find(owner => owner.SelectsItems && owner.Items.Exists(held => held.FullPath == item.FullPath)));

    public bool CanSelect(Key key, SelectionChange change)
        => Find(key).Exists(item => item.CanSelect && SelectionOwner(item.FullPath).ForAll(owner =>
            change == SelectionChange.Include ? item.Selected || owner.Properties.MultiSelectable || owner.SelectedCount is 0
                : change != SelectionChange.Exclude || !item.Selected || !owner.SelectionRequired || owner.SelectedCount > 1));

    [Description("No event where the item is already as the change leaves it, so neither focus nor the anchor of a range moves")]
    public Option<InputEvent> Select(Key key, SelectionChange change)
        => Find(key).Filter(item => CanSelect(item.FullPath, change) && change != (item.Selected ? SelectionChange.Include : SelectionChange.Exclude))
            .Bind(item => item.Act(change));

    [Description("An item joins the others where its list holds many, and takes their place where it holds one")]
    public Option<InputEvent> Select(Key key, bool selected)
        => Find(key).Filter(item => item.Selected != selected).Bind(item => Select(item.FullPath, !selected ? SelectionChange.Exclude
            : SelectionOwner(item.FullPath).Exists(static owner => owner.Properties.MultiSelectable) ? SelectionChange.Include : SelectionChange.Replace));

    public Seq<AccessibilityNode> TitledBy(Key key) => Find(key).Bind(node => Indexed.Titles.Value.Find(node.FullPath)).IfNone([]);

    public Option<AccessibilityNode> HitTest(SKPoint point, Option<Key> root = default, Func<AccessibilityNode, bool>? eligible = null)
        => root.Match(key => Find(key).ToSeq(), () => Roots.Rev())
            .Choose(start => toSeq(SuperEnumerable.TraverseDepthFirst((Node: start, Hit: false), entry => {
                bool contains = !entry.Hit && entry.Node.VisibleFrame.Exists(frame => frame.Contains(point));
                Seq<(AccessibilityNode Node, bool Hit)> children = entry.Hit || (!contains && entry.Node.Role == AccessibilityRole.ScrollArea)
                    ? [] : entry.Node.Children.Rev().Map(static child => (Node: child, Hit: false));
                return contains ? children.Add((entry.Node, true)) : children;
            })).Find(entry => entry.Hit && (eligible?.Invoke(entry.Node) ?? true)).Map(static entry => entry.Node)).Head;

    internal bool Contains(Seq<Key> path) => FindByPath(new Key.Path(path)).IsSome;

    private Index Indexed => s_indexes.GetValue(this, static tree => {
        Seq<(AccessibilityNode Node, Option<AccessibilityNode> Parent)> order = tree.Roots.Bind(static root =>
            toSeq(SuperEnumerable.TraverseDepthFirst((Node: root, Parent: Option<AccessibilityNode>.None),
                static held => held.Node.Children.Map(child => (child, Some(held.Node)))))).Strict();
        Seq<AccessibilityNode> nodes = order.Map(static entry => entry.Node).Strict();
        Lazy<HashMap<Key, AccessibilityNode>> byPath = new(() => toHashMap(nodes.Map(static node => (node.FullPath, node)).DistinctBy(static pair => pair.FullPath)));
        Lazy<ILookup<Key, AccessibilityNode>> byKey = new(() => nodes.Bind(static node =>
            Seq(node.Path.Last.Filter(key => key != node.Key), Some(node.Key).Filter(key => key != node.FullPath)).Somes().Map(key => (Key: key, Node: node)))
            .ToLookup(static entry => entry.Key, static entry => entry.Node));
        return new(nodes, byPath, byKey,
            Parents: new(() => toHashMap(order.Choose(static entry => entry.Parent.Map(parent => (entry.Node.FullPath, parent))).DistinctBy(static pair => pair.FullPath))),
            Titles: new(() => toHashMap(nodes.Choose(node => node.Properties.LabelledBy.Bind(key => byPath.Value.Find(key) || Optional(byKey.Value[key].TrySingle()))
                .Map(label => (Label: label.FullPath, Node: node))).GroupBy(static held => held.Label, static held => held.Node)
                .Select(static group => (group.Key, toSeq(group).Strict())))));
    });
}

public sealed record AccessibilityPeers<TPeer, TControl>(AccessibilityTree Tree) where TPeer : class where TControl : class {
    public static AccessibilityPeers<TPeer, TControl> Empty { get; } = new(AccessibilityTree.Empty);

    public HashMap<Key, TPeer> Peers { get; private init; }
    public HashMap<Key, TControl> Controls { get; private init; }

    public Option<TControl> Control(AccessibilityNode node) => node.NativeControl.Bind(Controls.Find);

    public Option<AccessibilityNode> Current(Key path, TPeer peer)
        => Peers.Find(path).Filter(held => ReferenceEquals(held, peer)).Bind(_ => Tree.FindByPath(path));

    [Description("Keeps the peer of each element that is still there. None where neither the tree nor a control changed")]
    public Option<(AccessibilityPeers<TPeer, TControl> Next, Seq<TPeer> Retired)> Reconciled(
        AccessibilityTree tree, HashMap<Key, TControl> controls, Func<TControl, bool> speaks, Func<Key, TPeer> create) {
        return ReferenceEquals(Tree, tree) && Controls.Count == controls.Count
            && controls.ForAll((key, control) => Controls.Find(key).Exists(prior => ReferenceEquals(prior, control))) ? None : Some(Replaced());

        (AccessibilityPeers<TPeer, TControl> Next, Seq<TPeer> Retired) Replaced() {
            HashMap<Key, TPeer> peers = toHashMap(tree.Flattened.Filter(node => !node.NativeControl.Bind(controls.Find).Exists(speaks)).DistinctBy(static node => node.FullPath)
                .Select(node => (node.FullPath, Tree.FindByPath(node.FullPath).Filter(prior => prior.Identity == node.Identity)
                    .Bind(prior => Peers.Find(prior.FullPath)).IfNone(() => create(node.FullPath)))));
            return (new(tree) { Controls = controls, Peers = peers }, toSeq(Peers.AsIterable())
                .Filter(held => peers.Find(held.Key).ForAll(kept => !ReferenceEquals(kept, held.Value))).Map(static held => held.Value).Strict());
        }
    }
}
