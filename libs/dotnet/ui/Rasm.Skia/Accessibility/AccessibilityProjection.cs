using Rasm.Editing;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Figures;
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
        bool Absorbed, bool Secret, Accessible Inherited, Seq<InputAction> InheritedActs, Seq<NamedAction> InheritedNames, HashSet<string> Superseded, HashMap<Seq<Key>, AccessGrid> Cells);

    private static readonly Seq<InputAction> s_offered = toSeq(InputAction.Items).Filter(static act => act.Offered || act == InputAction.SelectAll).Strict();
    private static readonly Seq<InputAction> s_directions = toSeq(InputAction.Items).Filter(static act => act.Toward.IsSome).Strict();

    private References Refs => field ??= ReferencesIn(tree.Layout);

    internal Seq<AccessibilityNode> Project()
        => Projected([tree.Layout], new Scope(None, [], Absorbed: false, Secret: false, Accessible.Derived, [], [], [], []), []).Run();

    // --- [REFERENCES]

    private static References ReferencesIn(LayoutNode root) {
        Seq<(LayoutNode Layout, bool Secret)> visible = toSeq(SuperEnumerable.TraverseDepthFirst((Layout: root, Secret: DeclaredSecret(root)),
            static entry => entry.Layout.Children.Filter(static child => child.Visible).Map(child => (child, entry.Secret || DeclaredSecret(child))))).Strict();
        Seq<(Seq<Key> Source, Key Target, bool Label)> links = visible.Bind(static entry => {
            LayoutNode node = entry.Layout;
            return node.View.Spoken.LabelledBy.Map(key => (Source: node.Path, Target: key, Label: true)).ToSeq()
                + node.View.Spoken.Relations.ToSeq().Bind(static rel => rel.Linked + rel.ActiveDescendant.ToSeq())
                    .Map(key => (Source: node.Path, Target: key, Label: false));
        }).Strict();
        HashSet<Key> wanted = toHashSet(links.Map(static pair => pair.Target));
        bool qualified = wanted.Exists(static key => key is Key.Path);
        HashMap<Key, Seq<(LayoutNode Layout, bool Secret)>> nodes = wanted.IsEmpty ? [] : toHashMap(visible.Bind(entry =>
            Seq(entry.Layout.Path.Last, qualified ? Some<Key>(new Key.Path(entry.Layout.Path)) : None).Somes().Distinct().Filter(wanted.Contains)
                .Map(key => (Key: key, Target: entry))).GroupBy(static held => held.Key, static held => held.Target)
            .Select(static group => (group.Key, toSeq(group).Strict())));
        return new(nodes, toHashMap(links.Choose(link => ResolveTarget(nodes, link.Source, link.Target).Map(held => (held.Layout.Path, link.Label)))
            .GroupBy(static target => target.Path, static target => target.Label).Select(static group => (group.Key, group.Any(static label => label)))));
    }

    private static Option<(LayoutNode Layout, bool Secret)> ResolveTarget(HashMap<Key, Seq<(LayoutNode Layout, bool Secret)>> nodes, Seq<Key> source, Key target)
        => nodes.Find(target).Bind(matches => matches.Filter(entry => entry.Layout.Path != source)
            .MinItemsBy(entry => (entry.Layout.Path.Last == Some(target), -source.AsSpan().CommonPrefixLength(entry.Layout.Path.AsSpan())))
            .TrySingle(zero: false, one: true, many: false, static (unique, entry) => unique ? Some(entry) : None));

    private Option<AccessRelations> ResolveRelations(
        Seq<Key> path, AccessRole role, Option<AccessRelations> relations, Option<InteractionOwner> here, Seq<AccessibilityNode> children) {
        Seq<AccessibilityNode> members = role.IsCollection ? AccessibilityNode.CollectOwned(role, children) : children;
        Option<Seq<Key>> lead = here.Bind(static owner => owner.Layout.Lead);
        Option<Key> active = Resolve(relations.Bind(static rel => rel.ActiveDescendant))
            || (role.Composite || lead.IsSome ? members.Find(static child => child.Focusable && child.Phase.Has(StyleState.Focused))
                || lead.Bind(wanted => members.Find(child => child.Path.StartsWith(wanted)))
                || members.Find(static child => child.Selected) : None).Map(static child => child.FullPath);
        return relations.Map(rel => rel with {
            Controls = Resolve(rel.Controls),
            DescribedBy = Resolve(rel.DescribedBy),
            ErrorMessage = Resolve(rel.ErrorMessage),
            ActiveDescendant = active,
            Owns = rel.Owns.Choose(key => Resolve(Some(key))).Distinct().Strict(),
        }) || active.Map(static key => new AccessRelations { ActiveDescendant = key });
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
            && face.View.Spoken.Role.Exists(static role => role == AccessRole.PopUpButton || role == AccessRole.MenuButton || role == AccessRole.Button)
            ? Some(face) : None;
        Option<bool> referenced = Refs.Targets.Find(layout.Path);
        bool labelled = referenced.IfNone(noneValue: false);
        bool protectedContent = scope.Secret || DeclaredSecret(layout) || collapsedFace.Exists(DeclaredSecret);
        bool secret = protectedContent || Masked(layout) || collapsedFace.Exists(static face => Masked(face));
        (Accessible rawAccessible, Seq<InputAction> acts) = Labeled(layout, scope.Absorbed && referenced.IsNone, protectedContent);
        Accessible accessible = collapsedFace.Map(child => rawAccessible.Combine(child.View.Spoken) with {
            Role = child.View.Spoken.Role == Some(AccessRole.MenuButton) ? child.View.Spoken.Role : rawAccessible.Role,
        }).IfNone(rawAccessible);
        Phase phase = collapsedFace.Map(child => Phase.Of(
            layout.Style.Phase.Marks.TryAdd(layout.Style.Phase.Tone).Union(child.Style.Phase.Marks).TryAdd(child.Style.Phase.Tone)))
            .IfNone(layout.Style.Phase);
        Accessible merged = accessible.Combine(scope.Inherited);
        Option<AccessGrid> metadata = Accessible.Merge(merged.Grid,
            scope.Cells.Find(layout.Path).Filter(_ => accessible.Role != Some(AccessRole.Row) && accessible.Role != Some(AccessRole.TreeItem)));
        Option<AccessRole> gridCell = metadata.Exists(static grid => grid.ColumnIndex.IsSome) && layout.View.Spoken.Role.IsNone && (accessible.Role == Some(AccessRole.Text)
            || (accessible.Role.IsNone && !protectedContent && Contents(layout).IsSome)) ? Some(AccessRole.GridCell) : None;
        Option<AccessRole> semanticRole = gridCell || accessible.Role || (labelled ? Some(AccessRole.Text)
            : referenced.IsSome || (merged.Live.Announces && layout.Children.Count is not 1) ? Some(AccessRole.Group) : None);
        Option<(AccessRole Role, SKRect Frame)> shown = semanticRole.Bind(held => (here.Map(static owner => owner.Bounds) || tree.Frame(layout.Path)).Map(frame => (held, frame)));
        Option<(Key Key, Option<string> Text)> caption = merged.LabelledBy.Bind(label => ResolveTarget(Refs.Nodes, layout.Path, label))
            .Map(static held => (Key: (Key)new Key.Path(held.Layout.Path), Text: held.Secret ? None
                : held.Layout.View.Spoken.Label || (Masked(held.Layout) ? None : held.Layout.View.Spoken.Value.Bind(static value => value is AccessValue.Text text ? Some(text.Value) : None))
                    || Contents(held.Layout)));
        Option<string> replacement = caption.Bind(static held => held.Text);
        HashSet<string> replaced = merged.Label.Filter(label => replacement.Exists(text => !string.Equals(text, label, StringComparison.Ordinal)))
            .Map(scope.Superseded.TryAdd).IfNone(scope.Superseded);
        bool covered = here.IsSome || semanticRole.Map(static held => held.NamedByContents).IfNone(scope.Absorbed);
        bool canAct = native.IsNone && !phase.Has(StyleState.Disabled);
        Seq<InputAction> ownActions = canAct ? control.Map(part => Offered(part, layout.Path, secret)).IfNone([]) + acts : [];
        Seq<InputAction> childActs = !canAct || (shown.IsSome && !ownActions.IsEmpty) ? [] : shown.IsSome ? scope.InheritedActs
            : scope.InheritedActs + (layout.Children.Count is 1 ? acts : acts.Filter(static act => act == InputAction.ShowMenu));
        Seq<NamedAction> ownNames = canAct ? CommandState.Named(layout.View.Behavior.Menu).Map(static command => new NamedAction(command.Key, command.Name)).Strict() : [];
        Seq<NamedAction> names = ownNames.IsEmpty ? scope.InheritedNames : ownNames;
        Accessible passed = shown.IsSome ? Accessible.Derived
            : layout.Children.Count is 1 ? merged
            : new Accessible { Label = merged.Label, Help = merged.Help, Shortcut = merged.Shortcut, LabelledBy = merged.LabelledBy, Live = merged.Live };
        bool row = semanticRole.Exists(role => role.IsGridRow(metadata));
        bool gridContainer = semanticRole == Some(AccessRole.Grid) || metadata.Exists(static grid => grid.IsContainer);
        HashMap<Seq<Key>, AccessGrid> cells = layout.View is View.Grid arranged && (gridContainer || row)
            && layout.Members.Exists(static member => member.View.Spoken.Grid.ForAll(static grid => grid.RowIndex.IsNone || grid.ColumnIndex.IsNone))
            ? toHashMap(from placed in Lattice.Of(layout, arranged).Cells
                        where placed.Layout.View.Spoken.Grid.ForAll(static grid => grid.RowIndex.IsNone || grid.ColumnIndex.IsNone)
                        select (placed.Layout.Path, new AccessGrid {
                            RowIndex = metadata.Bind(static grid => grid.RowIndex) || (gridContainer ? Some(placed.Line) : None),
                            ColumnIndex = placed.Track, RowSpan = placed.Down, ColumnSpan = placed.Across,
                        })) : [];
        Trampoline<Seq<AccessibilityNode>> nested = native.IsSome ? Trampoline.Pure(Seq<AccessibilityNode>())
            : Projected(collapsedFace.Map(static child => child.Children).IfNone(layout.Children),
                new Scope(owning, selectionTargets, covered, protectedContent, passed, childActs, !canAct || (shown.IsSome && !ownActions.IsEmpty) ? [] : names, replaced, cells), []);

        return from result in nested
               let combined = shown.IsSome ? merged : accessible
               let items = Listed(layout, combined, here, (result + Inline(layout, protectedContent)).Strict())
               select shown.Map(item => {
                   Option<string> name = replacement || accessible.Label
                       || (item.Role.NamedByContents && !protectedContent ? Contents(layout) : None) || scope.Inherited.Label;
                   bool title = labelled && item.Role == AccessRole.Text && !secret;
                   Accessible text = Text(layout, phase, control, combined, secret);
                   Option<AccessValue> value = secret ? None : (item.Role.Toggleable ? accessible.Value : text.Value)
                       || (title ? name.Map<AccessValue>(static label => new AccessValue.Text(label)) : None);
                   Option<AccessRange> range = secret ? None : Accessible.Merge(combined.Range, value.Bind(static held => held is AccessValue.Ranged ranged
                       ? Some(new AccessRange(ranged.Value, ranged.Min, ranged.Max) { Description = ranged.Description }) : None));
                   bool writable = native.IsNone && range.IsSome && !phase.Has(StyleState.Disabled)
                       && (item.Role == AccessRole.ScrollArea ? layout.View is View.Scroll && tree.ScrollerAt(layout.Path).Exists(static scroller => scroller.Overflow.Max > 0f)
                           : control.Exists(part => part.Enabled && part.Interaction is Interaction.Drag drag && drag.CanAssign(new HitTarget(tree, part, layout.Path))));
                   (Seq<AccessibilityNode> children, Option<AccessGrid> grid) = gridContainer ? Grid(metadata, items.Children)
                       : (row ? Indexed(items.Children, PhysicalAxis.Horizontal, metadata.Bind(static held => held.RowIndex)) : items.Children, metadata);
                   Accessible spoken = text with {
                       Role = item.Role,
                       Label = title ? None : name.Filter(label => !scope.Superseded.Contains(label)),
                       LabelledBy = caption.Map(static held => held.Key),
                       Value = value,
                       Range = range.Map(held => held with { Settable = writable }),
                       Relations = ResolveRelations(layout.Path, item.Role, combined.Relations, here, children),
                       Collection = items.Collection,
                       Grid = grid,
                   };
                   Seq<InputAction> actions = ownActions.IsEmpty ? [] : (ownActions + scope.InheritedActs).Distinct().Strict();
                   return Seq(new AccessibilityNode(native.IfNone(() => new Key.Path(layout.Path)), item.Role, spoken, actions, phase, item.Frame, children) {
                       Path = layout.Path,
                       Clip = Some(tree.Visible(layout.Path).IfNone(SKRect.Empty)),
                       NativeControl = native,
                       NamedActions = ownActions.IsEmpty ? [] : names,
                       IsSecret = secret,
                       CanSelect = canAct && item.Role.Selectable && selectionTargets.Exists(targets => targets.Contains(layout.Path)),
                   });
               }).IfNone(items.Children);
    }

    private Seq<AccessibilityNode> Inline(LayoutNode layout, bool secret)
        => layout.TextNode.Map(text => toSeq(text.Typeset.Groups.Keys.Order()).Choose(head =>
            from owner in tree.InteractionAt(layout.Path.Add(new Key.Position((uint)head)))
            let span = text.Written.Spans[head]
            let role = span.Role.Exists(static held => held.Is(StyleRole.Link)) ? AccessRole.Link : AccessRole.Button
            let masked = secret || Masked(text, head)
            let phase = Phase.Of(layout.Style.Phase.Marks.Remove(StyleState.Focused).TryAdd(layout.Style.Phase.Tone)
                .Union(span.States).Union(tree.Pass.Live.Find(owner.Path).IfNone([])))
            let label = masked ? None : Optional(string.Concat(text.Written.Spans.Skip(head).TakeWhile(held => held.Interaction == span.Interaction).Map(static held => held.Text)).TrimOrNullify())
            select new AccessibilityNode(new Key.Path(owner.Path), role, new Accessible { Role = role, Label = label },
                phase.Has(StyleState.Disabled) ? [] : Offered(owner, owner.Path, masked), phase, owner.Bounds, []) {
                Path = owner.Path,
                Clip = Some(tree.Visible(owner.Path).IfNone(SKRect.Empty)),
                IsSecret = masked,
            }).Strict()).IfNone([]);

    private Seq<InputAction> Offered(InteractionOwner owner, Seq<Key> path, bool secret) {
        HitTarget target = new(tree, owner, path);
        return owner.Enabled ? s_offered.Filter(act => (!secret || (act != InputAction.Copy && act != InputAction.Cut && act != InputAction.SelectAll))
            && (act != InputAction.ShowMenu || owner.Interaction is not Interaction.Choose)
            && (owner.Interaction.CanPerform(act, target) || (act == InputAction.Press && owner.Interaction is Interaction.Choose choice
                && choice.Acted(new Gesture.Perform(act) { Modifiers = KeyModifiers.Primary }, target).IsSome))).Strict() : [];
    }

    // --- [DESCRIPTIONS]

    private (Accessible Spoken, Seq<InputAction> Acts) Labeled(LayoutNode layout, bool absorbed, bool secret) {
        View view = layout.View;
        bool expanded = open.Contains(layout.Path);
        Option<AccessRole> interaction = view.Behavior.Link.Map(static _ => AccessRole.Link) || view.Behavior.Interaction.Bind(static part => part switch {
            Interaction.Enter or Interaction.Chord => Some(AccessRole.TextBox),
            Interaction.Select => Some(AccessRole.Text),
            Interaction.Press or Interaction.Browse => Some(AccessRole.Button),
            Interaction.Choose or Interaction.Drag or Interaction.Navigate or Interaction.Trace => None,
        });
        (Accessible description, Seq<InputAction> acts) = view switch {
            View.Opening opening when new OpenedView(layout, opening).IsSubmenu => (new Accessible { Expanded = expanded }, opening.Trigger.Acts
                + (expanded ? Seq(InputAction.Left, InputAction.Right) : Seq(tree.Layout.Cascade.Theme.Host.Format.Culture.TextInfo.IsRightToLeft ? InputAction.Left : InputAction.Right))),
            View.Opening { Trigger: var trigger } when layout.Preorder.Exists(static held => held.View.Behavior.Interaction.Exists(static part => part is Interaction.Enter)) => (Accessible.Derived, trigger.Acts),
            View.Opening { Trigger: var trigger }
                => (trigger.AnchorRole.Map(role => new Accessible { Role = role, Expanded = expanded }).IfNone(Accessible.Derived), trigger.Acts),
            View.Native => (new Accessible { Role = AccessRole.Group }, []),
            View.Scroll => tree.ScrollerAt(layout.Path).Map(scroller => {
                float extent = scroller.Overflow.Max;
                bool axisRange = extent > 0f && view.Spoken.Role.ForAll(static role => role == AccessRole.ScrollArea);
                Accessible scroll = new() {
                    Role = AccessRole.ScrollArea,
                    Range = axisRange ? Some(new AccessRange(scroller.Value, 0d, extent) {
                        SmallStep = scroller.Step, LargeStep = scroller.Overflow.Viewport,
                    }) : None,
                    Value = axisRange ? Some<AccessValue>(new AccessValue.Ranged(scroller.Value, 0d, extent)) : None,
                    Orientation = scroller.Axis,
                };
                return (scroll, s_directions.Filter(act => act.Toward.Bind(scroller.Navigated)
                    .Exists(value => scroller.Overflow.Clamped(value).CompareTo(scroller.Value) is not 0)));
            }).IfNone((Accessible.Derived, [])),
            View.Text when !absorbed && !secret => (new Accessible { Role = interaction || Some(AccessRole.Text) }, []),
            View.Plotted { Crosshair.IsSome: true } when !absorbed => layout.Preorder.Choose(static mark => mark.View.Key.IsSome ? mark.View.Inspectable : None).Strict() switch {
                [] => (Accessible.Derived, Seq<InputAction>()),
                var inspectable => (new Accessible { Role = AccessRole.Image },
                    s_directions.Filter(act => act.Toward.Exists(bearing => inspectable.Exists(figure => figure.Walks(bearing.Along))))),
            },
            View.Glyph or View.Image when !absorbed && view.Spoken.Label.IsSome => (new Accessible { Role = AccessRole.Image }, []),
            View.Flex or View.Grid or View.List or View.Scroll or View.Layers or View.Fitted or View.Overflowing or View.Plotted
                or View.Mark or View.Text or View.Glyph or View.Image or View.Component => (Accessible.Derived, []),
        };
        Option<AccessRole> root = layout.Path == tree.Layout.Path
            ? tree.Tier.Map<Option<AccessRole>>(panel: None, card: None, strip: None, tag: AccessRole.Tooltip, menu: AccessRole.Popover, modal: AccessRole.Dialog, body: None)
            : None;
        Option<AccessRole> inferredRole = root || description.Role || interaction;
        Accessible described = view.Spoken.Combine(inferredRole == description.Role ? description : description with { Role = inferredRole });
        return ((from chart in described.Chart
                 from frame in layout.Plotted(SKPoint.Empty)
                 let grids = (from member in layout.Children
                              where member.Path.Last == Some(Slots.Grid)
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
                 }).IfNone(described), view.Behavior.Menu.IsEmpty ? acts : acts.Add(InputAction.ShowMenu));
    }

    private static Accessible Text(LayoutNode layout, Phase phase, Option<InteractionOwner> control, Accessible spoken, bool secret) {
        Option<Interaction.Enter> entry = control.Bind(static owner => owner.Interaction is Interaction.Enter enter ? Some(enter) : None);
        Option<Interaction.Select> selectable = control.Bind(static owner => owner.Interaction is Interaction.Select select ? Some(select) : None);
        Option<string> refusal = entry.Bind(static enter => enter.Text.Refused).Map(static error => error.Message);
        Option<AccessValidation> validation = Accessible.Merge(spoken.Validation, phase.Has(StyleState.Refused) || refusal.IsSome
            ? Some(new AccessValidation(Invalid: true) { Message = refusal }) : None);
        Option<string> validationMessage = validation.Bind(static held => held.Message);
        Option<string> content = entry.Bind(static enter => enter.Text.Value) || layout.TextNode.Map(static written => written.Written.Content);
        Option<TextSelection> selection = content.Bind(text => selectable.Bind(select => select.Share(text))
            || entry.Bind(static enter => enter.Selection).Bind(static bound => bound.Value).Filter(held => string.Equals(held.Text, text, StringComparison.Ordinal)));
        bool editable = layout.View is View.Native || (!phase.Has(StyleState.Disabled) && entry.Exists(static enter => enter.Text.Settable));
        Option<AccessText> pattern = spoken.Text
            || entry.Map(static enter => new AccessText { MultiLine = enter.Rules.Lines > 1, Placeholder = enter.Rules.Placeholder, MaxLength = enter.Rules.Length })
            || selectable.Map(_ => new AccessText { MultiLine = layout.TextNode.Exists(static written => written.Typeset.Lines.Count > 1) });
        return spoken with {
            Value = secret ? None : spoken.Value || content.Filter(_ => pattern.IsSome).Map<AccessValue>(static held => new AccessValue.Text(held)),
            Help = spoken.Help.Filter(Exposed),
            StatusText = spoken.StatusText.Filter(Exposed),
            Validation = secret ? validation.Map(static held => held with { Message = None }) : validation,
            Text = pattern.Map(held => held with {
                ReadOnly = held.ReadOnly || !editable,
                Secret = secret,
                Selection = secret ? None : selectable.IsSome ? selection : selection || held.Selection,
            }),
        };

        bool Exposed(string message) => !secret || (Some(message) != refusal && Some(message) != validationMessage);
    }

    private static bool Masked(LayoutNode layout, Option<int> part = default)
        => layout is LayoutNode.Text text && text.Typeset.Runs.Exists(run => run.Face.Exists(static face => face.Masks) && (part.IsNone || run.Group == part));

    private static bool DeclaredSecret(LayoutNode layout)
        => layout.View.Spoken.Text.Exists(static text => text.Secret)
            || layout.View.Behavior.Interaction.Exists(static part => part is Interaction.Enter { Rules.Secret: true } or Interaction.Select { Secret: true });

    private static Option<string> Contents(LayoutNode layout) {
        Seq<LayoutNode> visible = DeclaredSecret(layout) ? [] : toSeq(SuperEnumerable.TraverseDepthFirst(layout, static parent =>
            parent.Children.Filter(static child => child.Visible && !DeclaredSecret(child) && child.View.Behavior.Interaction.IsNone))).Strict();
        return Accessible.Joined(visible.Choose(static node => node.TextNode).Map(static text => Masked(text)
                ? string.Concat(text.Typeset.Runs.Filter(static run => !run.Face.Exists(static face => face.Masks)).Map(static run => run.Text))
                : text.Written.Content))
            || Accessible.Joined(visible.Filter(static node => node.View is View.Glyph or View.Image)
                .Choose(static node => node.View.Spoken.Label));
    }

    // --- [COLLECTIONS]

    private static (Seq<AccessibilityNode> Children, Option<AccessSet> Collection) Listed(
        LayoutNode layout, Accessible spoken, Option<InteractionOwner> here, Seq<AccessibilityNode> children) {
        Option<int> size = layout.View.Case<View.List>().Map(static list => list.Keys.Count);
        HashMap<Key, int> positions = size.IsNone ? [] : toHashMap(layout.Members.Zip(layout.Ordinals)
            .Choose(static row => row.First.Path.Last.Map(key => (Key: key, Position: row.Second + 1))).DistinctBy(static entry => entry.Key));
        Seq<AccessibilityNode> realized = positions.IsEmpty ? children : children.Map(child =>
            (from key in child.Path.At(layout.Path.Count)
             from position in positions.Find(key)
             let item = new AccessSet {
                 PositionInSet = child.Role == AccessRole.GridCell ? None : Some(position),
                 SetSize = child.Role == AccessRole.GridCell ? None : size,
                 VirtualKey = child.FullPath,
             }
             select child with { Spoken = child.Spoken with { Collection = Accessible.Merge(child.Spoken.Collection, item) } }).IfNone(child)).Strict();
        return spoken.Role.Filter(static role => role.IsCollection).Map(role => {
            Seq<AccessibilityNode> owned = AccessibilityNode.CollectOwned(role, realized).Strict();
            Option<Interaction.Choose> choose = here.Bind(static owner => owner.Interaction is Interaction.Choose choice ? Some(choice) : None);
            int count = (size.ToSeq() + choose.Map(static part => part.Keys.Count).ToSeq()
                + owned.Choose(static item => item.Spoken.Collection.Bind(static set => set.SetSize))).Max(owned.Count);
            bool virtualized = size.IsSome || owned.Exists(static child => child.Virtual);
            Option<Selection> selected = choose.Bind(static part => part.Chosen).Bind(static bound => bound.Value);
            Option<AccessSet> set = Accessible.Merge(spoken.Collection, new AccessSet { SetSize = Some(count) })
                .Map(held => held with {
                    MultiSelectable = selected.Map(static selection => selection is Selection.Many).IfNone(held.MultiSelectable),
                    SelectedCount = selected.Map(static selection => selection.Ordered.Distinct().Count) || held.SelectedCount,
                });
            Seq<AccessibilityNode> numbered = virtualized || role == AccessRole.Grid || owned.IsEmpty ? realized
                : Number(realized, 0, child => child.OwnedBy(role), (child, index) => {
                    AccessSet position = new() { PositionInSet = index + 1, SetSize = count };
                    return (child with { Spoken = child.Spoken with { Collection = Accessible.Merge(child.Spoken.Collection, position) } }, index + 1);
                }).Nodes;
            return (Children: numbered, Collection: set);
        }).IfNone((Children: realized, spoken.Collection));
    }

    private static Seq<AccessibilityNode> Indexed(Seq<AccessibilityNode> children, PhysicalAxis along, Option<int> enclosingRow = default)
        => Number(children, 0, child => along == PhysicalAxis.Vertical ? child.GridRow : child.OwnedBy(AccessRole.Row), (child, offset) => {
            AccessGrid grid = child.Spoken.Grid.IfNone(static () => new AccessGrid());
            int index = grid.Index(along).IfNone(offset);
            AccessGrid positioned = along == PhysicalAxis.Vertical ? grid with { RowIndex = index } : grid with { RowIndex = grid.RowIndex || enclosingRow, ColumnIndex = index };
            return (grid == positioned ? child : child with {
                Spoken = child.Spoken with { Grid = positioned },
                Children = along == PhysicalAxis.Vertical ? Indexed(child.Children, PhysicalAxis.Horizontal, index) : child.Children,
            }, positioned.End(along).Filter(end => end > offset).IfNone(offset));
        }).Nodes;

    private static (Seq<AccessibilityNode> Children, Option<AccessGrid> Grid) Grid(
        Option<AccessGrid> existing, Seq<AccessibilityNode> children) {
        Seq<AccessibilityNode> indexed = AccessibilityNode.CollectOwned(AccessRole.Grid, children).Exists(static item => item.Virtual) ? children : Indexed(children, PhysicalAxis.Vertical);
        Seq<AccessibilityNode> members = AccessibilityNode.CollectOwned(AccessRole.Grid, indexed).Strict();
        Seq<AccessibilityNode> rows = members.Filter(static item => item.GridRow);
        Seq<AccessibilityNode> cells = members.Bind(static item => item.GridRow ? item.GridCells : Seq(item));
        int rowCount = int.Max(rows.Count, Extent(cells + rows, PhysicalAxis.Vertical));
        int columnCount = Extent(cells, PhysicalAxis.Horizontal);
        return (indexed, Accessible.Merge(existing, new AccessGrid {
            RowCount = rowCount > 0 ? Some(rowCount) : None,
            ColumnCount = columnCount > 0 ? Some(columnCount) : None,
        }));

        static int Extent(Seq<AccessibilityNode> nodes, PhysicalAxis along)
            => nodes.Choose(node => node.Spoken.Grid.Bind(grid => grid.End(along))).Max(0);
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
