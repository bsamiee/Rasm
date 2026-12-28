using Accessibility;
using AppKit;
using CoreGraphics;
using Foundation;
using ObjCRuntime;
using Rasm.Editing;
using Rasm.Editing.Quantities;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.AppKit;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class AppKitAccessibility : NSAccessibilityElement, IAXChart {
    private static readonly HashMap<string, InputAction> s_actions = HashMap(
        ("accessibilityPerformPress", InputAction.Press), ("accessibilityPerformIncrement", InputAction.Increment),
        ("accessibilityPerformDecrement", InputAction.Decrement), ("accessibilityPerformShowMenu", InputAction.ShowMenu),
        ("accessibilityPerformCancel", InputAction.Cancel), ("accessibilityPerformConfirm", InputAction.Confirm),
        ("accessibilityPerformDelete", InputAction.Delete));

    private readonly AppKitAccessibilityTree? _tree;
    private readonly Option<Key> _target;

    internal AppKitAccessibility(AppKitAccessibilityTree tree, Key target) {
        (_tree, _target) = (tree, Some(target));
        AccessibilityElement = true;
    }

    internal AppKitAccessibility(NativeHandle handle) : base(handle) { }

    private Option<(AppKitAccessibilityTree Tree, AccessibilityNode Node)> Current
        => from tree in Optional(_tree)
           from key in _target
           from node in tree.Current(key, this)
           select (tree, node);

    private Option<AccessibilityNode> Node => Current.Map(static current => current.Node);

    private Option<NavigableText> Text => Current.Map(static current => current.Node.Text(current.Tree.Entering));

    private bool Sent(Func<AccessibilityNode, Option<InputEvent>> read) => Current.Exists(held => read(held.Node).Exists(held.Tree.Send));

    private bool Sent(InputAction act) => Sent(node => node.Perform(act));

    private bool Edited(Func<NavigableText, Option<InputEvent>> read) => Current.Exists(held => read(held.Node.Text(held.Tree.Entering)).Exists(held.Tree.Send));

    // --- [UPDATES]

    internal Unit Update(AccessibilityNode node, AppKitAccessibilityTree tree) {
        AccessibilityProperties properties = node.Properties;
        (NSString role, Option<NSString> subrole) = AppKitAccessibilityTree.RoleOf(node);
        AccessibilityParent = tree.Parent(node);
        AccessibilityIdentifier = node.FullPath.ToString();
        AccessibilityRole = role.ToString();
        AccessibilitySubrole = subrole.Map(static held => held.ToString()).ValueUnsafe();
        AccessibilityLabel = properties.Label.ValueUnsafe();
        AccessibilityTitleUIElement = properties.LabelledBy.Bind(tree.Find).ValueUnsafe();
        AccessibilityServesAsTitleForUIElements = [.. tree.Tree.TitledBy(node.FullPath).Choose(tree.Element)];
        AccessibilityLinkedUIElements = [.. properties.Linked.Choose(tree.Find)];
        AccessibilitySharedFocusElements = [.. properties.ActiveDescendant.Bind(tree.Find).ToSeq()];
        AccessibilityHelp = AccessibilityProperties.Joined(properties.Description.ToSeq() + properties.StatusText.ToSeq(), distinct: true).ValueUnsafe();
        AccessibilityRequired = properties.Required;
        AccessibilityEnabled = node.Enabled;
        AccessibilityHidden = node.VisibleFrame.IsNone;
        AccessibilityModal = AppKitAccessibilityTree.Modal(node);

        bool expanded = properties.Expanded.Exists(identity);
        AccessibilityExpanded = expanded;
        AccessibilityDisclosed = expanded;
        AccessibilityDisclosureLevel = properties.Level.Map(static level => int.Max(1, level) - 1).IfNone(0);
        AccessibilityIndex = properties.PositionInSet.Map(static position => (nint)(int.Max(1, position) - 1)).IfNone(0);
        AccessibilityOrientation = properties.Orientation
            .Map(static along => along.Map(horizontal: NSAccessibilityOrientation.Horizontal, vertical: NSAccessibilityOrientation.Vertical))
            .IfNone(NSAccessibilityOrientation.Unknown);
        AccessibilityPlaceholderValue = properties.Placeholder.ValueUnsafe();

        AccessibilityRowIndexRange = IndexRange(PhysicalAxis.Vertical);
        AccessibilityColumnIndexRange = IndexRange(PhysicalAxis.Horizontal);
        bool hasGrid = node.HasGrid;
        Seq<AccessibilityNode> rows = AppKitAccessibilityTree.Rows(node);
        Seq<AccessibilityNode> cells = hasGrid ? node.GridCells : [];
        AccessibilityRows = [.. rows.Choose(tree.Element)];
        AccessibilityVisibleRows = [.. rows.Filter(static row => row.VisibleFrame.IsSome).Choose(tree.Element)];
        AccessibilitySelectedRows = [.. rows.Filter(static row => row.Selected).Choose(tree.Element)];
        AccessibilityVisibleCells = [.. cells.Filter(static cell => cell.VisibleFrame.IsSome).Choose(tree.Element)];
        AccessibilitySelectedCells = [.. cells.Filter(static cell => cell.Selected).Choose(tree.Element)];
        AccessibilityRowCount = hasGrid ? node.GridCount(PhysicalAxis.Vertical) : rows.Count;
        AccessibilityColumnCount = hasGrid ? node.GridCount(PhysicalAxis.Horizontal) : 0;
        AccessibilityColumnHeaderUIElements = hasGrid ? [.. node.GridHeaders(PhysicalAxis.Horizontal).Choose(tree.Element)] : [];
        AccessibilityRowHeaderUIElements = hasGrid ? [.. node.GridHeaders(PhysicalAxis.Vertical).Choose(tree.Element)] : [];
        Seq<AccessibilityNode> items = node.Role.Owns.IsSome ? node.Items : node.Children;
        AccessibilitySelectedChildren = [.. items.Filter(static child => child.Selected).Choose(tree.Element)];
        AccessibilityChildren = [.. tree.ChildrenFor(node.Children)];
        AccessibilityChildrenInNavigationOrder = tree.NavigationFor(node.Children);
        AccessibilityCustomActions = node.Enabled
            ? [
                .. node.Actions.Filter(static act => !s_actions.Exists((_, standard) => standard == act))
                    .Map(act => new NSAccessibilityCustomAction(act.Label(tree.Tree.Format.Culture), () => Sent(act))),
                .. node.NamedActions.Map(action => new NSAccessibilityCustomAction(action.Name, () => Sent(held => held.Invoke(action.Command)))),
            ]
            : [];
        return unit;

        NSRange IndexRange(PhysicalAxis axis) => properties.Grid.Bind(grid => grid.Index(axis)
            .Map(index => new NSRange(index, grid.Span(axis)))).IfNone(default(NSRange));
    }

    // --- [ATTRIBUTES]

    public override CGRect AccessibilityFrame => Current.Map(static held => held.Tree.Screened(held.Node.Frame)).IfNone(CGRect.Empty);

    public override NSObject? AccessibilityMinValue {
        get => Node.Bind(static node => node.Properties.Range).Map<NSObject>(static range => NSNumber.FromDouble(range.Min)).ValueUnsafe();
        set => base.AccessibilityMinValue = value;
    }

    public override NSObject? AccessibilityMaxValue {
        get => Node.Bind(static node => node.Properties.Range).Map<NSObject>(static range => NSNumber.FromDouble(range.Max)).ValueUnsafe();
        set => base.AccessibilityMaxValue = value;
    }

    public override string? AccessibilityValueDescription {
        get => Words.ValueUnsafe();
        set => base.AccessibilityValueDescription = value;
    }

    private Option<string> Words
        => Current.Filter(static held => !held.Node.Properties.Secret)
            .Bind(static held => held.Node.Text(held.Tree.Entering).Spoken(held.Tree.Tree.Format) || held.Node.Properties.StatusText);

    public override NSObject? AccessibilityValue {
        get => Node.Bind(node => AppKitAccessibilityTree.Checkable(node)
            ? Some<NSObject>(NSNumber.FromInt32(node.Checked.Map(static on => on ? 1 : 0).IfNone(2)))
            : node.Properties.Range.Map<NSObject>(static range => NSNumber.FromDouble(range.Value)) || Words.Map<NSObject>(static value => new NSString(value))).ValueUnsafe();
        set => ignore(value switch {
            NSNumber { DoubleValue: var number } => Sent(node => node.Assign(number)),
            NSString content => Edited(text => text.Assign(content.ToString())),
            _ => false,
        });
    }

    public override bool AccessibilityFocused {
        get => Node.Exists(static node => node.Phase.Has(StyleState.Focused));
        set => ignore(value && Sent(static node => node.Focus));
    }

    public override bool AccessibilitySelected {
        get => Node.Exists(static node => node.Selected);
        set => ignore(Current.Filter(held => held.Node.Selected != value).Exists(held => held.Tree.Tree.Select(held.Node.FullPath,
            !value ? SelectionChange.Exclude
                : held.Tree.Tree.SelectionOwner(held.Node.FullPath).Exists(static owner => owner.Properties.MultiSelectable) ? SelectionChange.Include : SelectionChange.Replace)
            .Exists(held.Tree.Send)));
    }

    public override NSObject? GetAccessibilityCellForColumn(nint column, nint row)
        => column is >= 0 and <= int.MaxValue && row is >= 0 and <= int.MaxValue
            ? Current.Filter(static held => held.Node.HasGrid)
                .Bind(held => held.Node.CellAt((int)row, (int)column).Bind(held.Tree.Element)).ValueUnsafe()
            : null;

    public AXChartDescriptor? AccessibilityChartDescriptor {
        get => Current.Bind(static held => held.Node.Properties.Chart.Map(chart => Described(chart, held.Tree.Tree.Format))).ValueUnsafe();
        set => ignore(value);
    }

    private static AXChartDescriptor Described(ChartDescription chart, QuantityFormat format) {
        Seq<(PhysicalAxis Along, AXNumericDataAxisDescriptor Axis)> axes = chart.Axes.Map(held => (held.Along, new AXNumericDataAxisDescriptor(held.Title.IfNone(""),
            held.Axis.Domain.Low, held.Axis.Domain.High, [.. chart.Gridlines.Find(held.Along).IfNone([]).Map(static at => NSNumber.FromFloat(at))],
            value => new NSString(held.Axis.Spoken((float)value, format))))).Strict();
        Option<AXNumericDataAxisDescriptor> across = axes.Find(static held => held.Along == PhysicalAxis.Horizontal).Map(static held => held.Axis);
        Option<AXNumericDataAxisDescriptor> up = axes.Find(static held => held.Along == PhysicalAxis.Vertical).Map(static held => held.Axis);
        return new(chart.Title, chart.Summary.ValueUnsafe(), across.IfNone(static () => new AXNumericDataAxisDescriptor("", 0d, 1d, [], static _ => new NSString())), up.ValueUnsafe(),
            [.. chart.Series.Map(series => new AXDataSeriesDescriptor(series.Label, series.Figure is Figure.Path or Figure.Curve or Figure.Graph,
                [.. series.Figure.Tabular(series.Plane, format).Map(static datum => new AXDataPoint(AXDataPointValue.CreateValueWithNumber(datum.Value.X),
                    AXDataPointValue.CreateValueWithNumber(datum.Value.Y), additionalValues: null, datum.Formatted))]))]);
    }

    // --- [TEXT]

    public override nint AccessibilityNumberOfCharacters {
        get => Text.Map(static text => (nint)text.Length).IfNone(0);
        set => base.AccessibilityNumberOfCharacters = value;
    }

    public override string? AccessibilitySelectedText {
        get => Text.Filter(static text => text.Navigable).Bind(static text =>
            text.Content.Map(content => content[text.SelectedRange.Start..text.SelectedRange.End])).ValueUnsafe();
        set => ignore(value is not null && Edited(text => text.Insert(value)));
    }

    public override NSValue[]? AccessibilitySelectedTextRanges {
        get => Text.Filter(static text => text.Navigable && text.Content.IsSome)
            .Map<NSValue[]>(static text => [NSValue.FromRange(CocoaRange(text.SelectedRange))]).IfNone([]);
        set => ignore(value is [var single] && Selected(single.RangeValue));
    }

    public override nint AccessibilityInsertionPointLineNumber {
        get => Text.Bind(static text => text.Session.Bind(static session => session.Geometry.Map(geometry =>
            (nint)geometry.CaretAt(session.Selection.Focus, session.Selection.Affinity).Line))).IfNone(0);
        set => base.AccessibilityInsertionPointLineNumber = value;
    }

    public override NSRange AccessibilitySelectedTextRange {
        get => Text.Map(static text => CocoaRange(text.SelectedRange)).IfNone(default(NSRange));
        set => ignore(Selected(value));
    }

    private bool Selected(NSRange range) => Edited(text => text.Select(ClampedRange(text.Length, range)));

    public override NSRange AccessibilityVisibleCharacterRange {
        get => Text.Bind(static text => {
            Seq<(int Start, int End)> visible = text.VisibleRanges;
            return from first in visible.Head
                   from last in visible.Last
                   select CocoaRange((first.Start, last.End));
        }).IfNone(default(NSRange));
        set => base.AccessibilityVisibleCharacterRange = value;
    }

    public override string? GetAccessibilityString(NSRange range)
        => Text.Bind(static text => text.Content).Map(content => {
            (int start, int end) = ClampedRange(content.Length, range);
            return content[start..end];
        }).ValueUnsafe();

    public override NSAttributedString? GetAccessibilityAttributedString(NSRange range)
        => GetAccessibilityString(range) is { } text ? new NSAttributedString(text) : null;

    public override CGRect GetAccessibilityFrame(NSRange range)
        => Current.Bind(held => {
            NavigableText text = held.Node.Text(held.Tree.Entering);
            return text.Content.Map(content => {
                Seq<SKRect> rects = text.Rectangles(ClampedRange(content.Length, range));
                return rects.Head.Map(first => held.Tree.Screened(rects.Tail.Fold(first, SKRect.Union))).IfNone(CGRect.Empty);
            });
        }).IfNone(CGRect.Empty);

    public override nint GetAccessibilityLine(nint index)
        => Text.Bind(text => text.Session.Bind(session => session.Geometry.Map(geometry =>
            (nint)geometry.CaretAt((int)nint.Clamp(index, 0, session.Selection.Length), session.AffinityAt(int.CreateSaturating(index))).Line))).IfNone(0);

    public override NSRange GetAccessibilityRangeForLine(nint line)
        => line is >= 0 and <= int.MaxValue
            ? Text.Bind(text => text.Geometry.Filter(static geometry => !geometry.VisualLines.IsEmpty)
                .Match(Some: geometry => geometry.VisualLines.At((int)line).Map(static row => CocoaRange((row.Start, row.End))),
                    None: () => text.Content.Filter(_ => line == 0).Map(static content => new NSRange(0, content.Length))))
                .IfNone(default(NSRange))
            : default;

    public override NSRange GetAccessibilityRange(CGPoint point)
        => (from held in Current
            let text = held.Node.Text(held.Tree.Entering)
            from local in held.Tree.LocalFromScreen(point)
            from index in text.Geometry.Bind(geometry => geometry.CharacterAt(local))
            select CocoaRange(text.Character(index))).IfNone(default(NSRange));

    public override NSRange GetAccessibilityRange(nint index)
        => Text.Map(text => CocoaRange(text.Character(int.CreateSaturating(index)))).IfNone(default(NSRange));

    private static (int Start, int End) ClampedRange(int length, NSRange range) {
        int start = (int)nint.Clamp(range.Location, 0, length);
        int count = (int)nint.Clamp(range.Length, 0, length - start);
        return (start, start + count);
    }

    private static NSRange CocoaRange((int Start, int End) span) => new(span.Start, span.End - span.Start);

    // --- [ACTIONS]

    public override bool IsAccessibilitySelectorAllowed(Selector selector)
        => selector.Name switch {
            "accessibilityPerformPick" => Node.Exists(static node => node.Role.Selectable && node.Offers(InputAction.Press)),
            "setAccessibilityValue:" => Node.Exists(static node => node.WritableRange.IsSome) || Text.Exists(static text => text.Writable),
            "setAccessibilityFocused:" => Node.Exists(static node => node.Focusable),
            "setAccessibilitySelected:" => Node.Exists(static node => node.CanSelect),
            "setAccessibilitySelectedTextRange:" or "setAccessibilitySelectedTextRanges:" => Text.Exists(static text => text.Selectable),
            "setAccessibilitySelectedText:" => Text.Exists(static text => text.Writable && text.Session.IsSome),
            "accessibilityCellForColumn:row:" => Node.Exists(static node => node.HasGrid),
            "accessibilityChartDescriptor" => Node.Exists(static node => node.Properties.Chart.IsSome),
            "accessibilitySelectedText" or "accessibilitySelectedTextRange" or "accessibilitySelectedTextRanges" or "accessibilityInsertionPointLineNumber"
                => Text.Exists(static text => text.Navigable && text.Content.IsSome),
            "accessibilityNumberOfCharacters" or "accessibilityVisibleCharacterRange" or "accessibilityStringForRange:" or "accessibilityAttributedStringForRange:"
                or "accessibilityLineForIndex:" or "accessibilityRangeForLine:" or "accessibilityRangeForIndex:"
                => Text.Exists(static text => text.Content.IsSome),
            "accessibilityRangeForPosition:" or "accessibilityFrameForRange:" => Text.Exists(static text => text.Geometry.IsSome),
            "setAccessibilitySelectedChildren:" or "setAccessibilitySelectedRows:"
                or "setAccessibilitySelectedCells:" or "setAccessibilityChartDescriptor:"
                or "setAccessibilityVisibleCharacterRange:" or "setAccessibilityExpanded:" or "setAccessibilityDisclosed:"
                or "setAccessibilityValueDescription:" or "setAccessibilityMaxValue:" or "setAccessibilityMinValue:"
                or "setAccessibilityInsertionPointLineNumber:" or "setAccessibilityNumberOfCharacters:" => false,
            var name => s_actions.Find(name).Map(act => Node.Exists(node => node.Offers(act)))
                .IfNone(() => base.IsAccessibilitySelectorAllowed(selector)),
        };

    public override bool AccessibilityPerformPress() => Sent(InputAction.Press);

    public override bool AccessibilityPerformIncrement() => Sent(InputAction.Increment);

    public override bool AccessibilityPerformDecrement() => Sent(InputAction.Decrement);

    public override bool AccessibilityPerformShowMenu() => Sent(InputAction.ShowMenu);

    public override bool AccessibilityPerformCancel() => Sent(InputAction.Cancel);

    public override bool AccessibilityPerformConfirm() => Sent(InputAction.Confirm);

    public override bool AccessibilityPerformPick() => Sent(static node => node.Role.Selectable ? node.Perform(InputAction.Press) : None);

    public override bool AccessibilityPerformDelete() => Sent(InputAction.Delete);
}

internal sealed class AppKitAccessibilityTree(NSView pane, Func<InputEvent, bool> send) {
    private AccessibilityPeers<AppKitAccessibility, NSView> _elements = AccessibilityPeers<AppKitAccessibility, NSView>.Empty;

    internal Option<TextSession> Entering { get; private set; }

    internal AccessibilityTree Tree => _elements.Tree;

    internal Seq<NSObject> Children => ChildrenFor(Tree.Roots);

    internal NSAccessibilityElement[]? Navigation => NavigationFor(Tree.Roots);

    internal Option<AccessibilityNode> FocusedNode
        => Entering.Bind(session => Tree.Find(session.Field)) || Tree.Flattened.Find(static node => node.Phase.Has(StyleState.Focused));

    internal Option<NSObject> Focused => FocusedNode.Bind(node => FocusFor(node.FullPath));

    internal Option<NSObject> FocusFor(Key key) => Tree.Find(key).Bind(node => node.Properties.ActiveDescendant.Bind(Find) || Element(node));

    internal Seq<NSObject> ChildrenFor(Seq<AccessibilityNode> nodes) => nodes.Choose(Element);

    internal NSAccessibilityElement[]? NavigationFor(Seq<AccessibilityNode> nodes)
        => nodes.Exists(node => _elements.Control(node).IsSome) ? null : [.. ChildrenFor(nodes).OfType<NSAccessibilityElement>()];

    internal Option<NSObject> Element(AccessibilityNode node)
        => _elements.Control(node).Map(static NSObject (view) => view)
            || _elements.Peers.Find(node.FullPath).Map(static NSObject (element) => element);

    internal Option<NSObject> Find(Key key) => Tree.Find(key).Bind(Element);

    internal Option<AccessibilityNode> Current(Key path, AppKitAccessibility peer) => _elements.Current(path, peer);

    internal bool Send(InputEvent input) => send(input);

    internal NSObject Parent(AccessibilityNode node) => Tree.ParentOf(node.FullPath).Bind(Element).IfNone(pane);

    internal Unit Published(AccessibilityTree tree, Seq<AccessibilityNotice> notices, Option<TextSession> entering, HashMap<Key, NSView> controls) {
        Entering = entering;
        (AccessibilityPeers<AppKitAccessibility, NSView> next, Seq<AppKitAccessibility> retired) =
            _elements.Reconciled(tree, controls, static _ => true, key => new AppKitAccessibility(this, key));
        if (!ReferenceEquals(next, _elements)) {
            _elements = next;
            retired.Iter(static peer => peer.Dispose());
            next.Peers.Iter((key, peer) => tree.FindByPath(key).Iter(node => ignore(peer.Update(node, this))));
        }

        return notices.Iter(notice => ignore(Posted(notice)));
    }

    internal Option<NSObject> HitTest(CGPoint point)
        => LocalFromScreen(point).Bind(local => Tree.HitTest(local, eligible: node => _elements.Control(node)
            .ForAll(view => !view.IsHiddenOrHasHiddenAncestor && view.Bounds.Contains(view.ConvertPointFromView(new CGPoint(local.X, local.Y), pane)))))
            .Bind(Element).Map(element => element is NSView view ? view.GetAccessibilityHitTest(point) ?? view : element);

    internal Option<SKPoint> LocalFromScreen(CGPoint point)
        => Optional(pane.Window).Map(window => {
            CGPoint local = pane.ConvertPointFromView(window.ConvertPointFromScreen(point), aView: null);
            return new SKPoint((float)local.X, (float)local.Y);
        });

    internal CGRect Screened(SKRect frame) => pane.Window is null
        ? CGRect.Empty : NSAccessibility.GetFrameInView(pane, new CGRect(frame.Left, frame.Top, frame.Width, frame.Height));

    internal Unit Clear() => Published(AccessibilityTree.Empty, [], None, []);

    // --- [ROLES]

    internal static (NSString Role, Option<NSString> Subrole) RoleOf(AccessibilityNode node)
        => node.Role.Map<(NSString Role, Option<NSString> Subrole)>(
            text: (NSAccessibilityRoles.StaticTextRole, None),
            image: (NSAccessibilityRoles.ImageRole, None),
            heading: (NSAccessibilityRoles.HeadingRole, None),
            link: (NSAccessibilityRoles.LinkRole, None),
            button: (NSAccessibilityRoles.ButtonRole, None),
            menuButton: (NSAccessibilityRoles.MenuButtonRole, None),
            popUpButton: (NSAccessibilityRoles.PopUpButtonRole, None),
            disclosure: (NSAccessibilityRoles.DisclosureTriangleRole, None),
            checkBox: (NSAccessibilityRoles.CheckBoxRole, None),
            @switch: (NSAccessibilityRoles.CheckBoxRole, NSAccessibilitySubroles.SwitchSubrole),
            radio: (NSAccessibilityRoles.RadioButtonRole, None),
            tab: (NSAccessibilityRoles.RadioButtonRole, NSAccessibilitySubroles.TabButtonSubrole),
            listItem: (NSAccessibilityRoles.GroupRole, None),
            treeItem: (NSAccessibilityRoles.RowRole, NSAccessibilitySubroles.OutlineRowSubrole),
            gridCell: (NSAccessibilityRoles.CellRole, None),
            menuItem: (NSAccessibilityRoles.MenuItemRole, None),
            slider: (NSAccessibilityRoles.SliderRole, None),
            handle: (NSAccessibilityRoles.HandleRole, None),
            separator: (NSAccessibilityRoles.SplitterRole, None),
            textBox: (node.Properties.MultiLine ? NSAccessibilityRoles.TextAreaRole : NSAccessibilityRoles.TextFieldRole,
                node.Properties.Secret ? Some(NSAccessibilitySubroles.SecureTextFieldSubrole) : None),
            comboBox: (NSAccessibilityRoles.ComboBoxRole, None),
            progressBar: (NSAccessibilityRoles.ProgressIndicatorRole, None),
            group: (NSAccessibilityRoles.GroupRole, None),
            scrollArea: (NSAccessibilityRoles.ScrollAreaRole, None),
            status: (NSAccessibilityRoles.StaticTextRole, None),
            dialog: (NSAccessibilityRoles.GroupRole, NSAccessibilitySubroles.DialogSubrole),
            popover: (NSAccessibilityRoles.PopoverRole, None),
            tooltip: (NSAccessibilityRoles.HelpTagRole, None),
            toolbar: (NSAccessibilityRoles.ToolbarRole, None),
            radioGroup: (NSAccessibilityRoles.RadioGroupRole, None),
            tabList: (NSAccessibilityRoles.TabGroupRole, None),
            list: (NSAccessibilityRoles.ListRole, None),
            tree: (NSAccessibilityRoles.OutlineRole, None),
            row: (NSAccessibilityRoles.RowRole, NSAccessibilitySubroles.TableRowSubrole),
            grid: (NSAccessibilityRoles.TableRole, None),
            menu: (NSAccessibilityRoles.MenuRole, None));

    internal static bool Checkable(AccessibilityNode node) => node.Role.Toggleable || node.Role == AccessibilityRole.Radio || node.Role == AccessibilityRole.Tab;

    internal static bool Modal(AccessibilityNode node) => node.Role == AccessibilityRole.Dialog;

    internal static Seq<AccessibilityNode> Rows(AccessibilityNode node) => node.HasGrid ? node.GridRows : node.Role == AccessibilityRole.Tree ? node.Items : [];

    // --- [NOTIFICATIONS]

    private Unit Posted(AccessibilityNotice notice)
        => notice switch {
            AccessibilityNotice.Announced(_, var words, var live) => Announced(words, live, pane),
            AccessibilityNotice.FocusChanged focus => Notified(FocusFor(focus.Element), NSView.UIElementFocusedChangedNotification),
            AccessibilityNotice.Changed(var element, var details) => Changed(element.Bind(Tree.Find), details)
                .Iter(name => ignore(Notified(element.Bind(Find) || Some<NSObject>(pane), name))),
        };

    private static Seq<NSString> Changed(Option<AccessibilityNode> node, AccessibilityChangeKind details) {
        const AccessibilityChangeKind Value = AccessibilityChangeKind.Value | AccessibilityChangeKind.Range | AccessibilityChangeKind.Text
            | AccessibilityChangeKind.Validation | AccessibilityChangeKind.Live;
        const AccessibilityChangeKind Layout = AccessibilityChangeKind.Structure | AccessibilityChangeKind.Geometry | AccessibilityChangeKind.Role;
        Seq<NSString> names = Seq<(AccessibilityChangeKind When, NSString Name)>(
                (AccessibilityChangeKind.Label, NSView.TitleChangedNotification),
                (Value, NSView.ValueChangedNotification),
                (AccessibilityChangeKind.Selection, node.Map(static held => Selection(held)).IfNone(NSView.SelectedChildrenChangedNotification)),
                (AccessibilityChangeKind.Expanded, node.Exists(static held => held.Properties.Expanded.Exists(identity)) ? NSView.RowExpandedNotification : NSView.RowCollapsedNotification),
                (AccessibilityChangeKind.Grid, NSView.RowCountChangedNotification),
                (Layout, NSView.LayoutChangedNotification))
            .Filter(row => (details & row.When) is not AccessibilityChangeKind.None).Map(static row => row.Name).Strict();
        return names.IsEmpty ? [NSView.ValueChangedNotification] : names;
    }

    private static NSString Selection(AccessibilityNode node)
        => node switch {
            { Properties.Secret: false, HasText: true } => NSView.SelectedTextChangedNotification,
            _ when !Rows(node).IsEmpty || node.Role == AccessibilityRole.Tree => NSView.SelectedRowsChangedNotification,
            { HasGrid: true } => NSView.SelectedCellsChangedNotification,
            _ => NSView.SelectedChildrenChangedNotification,
        };

    private static Unit Notified(Option<NSObject> target, NSString notification) => target.Iter(held => NSAccessibility.PostNotification(held, notification));

    internal static Unit Announced(string words, LiveRegion live, NSView pane) {
        using NSString text = new(words);
        NSNumber priority = NSNumber.FromInt64((long)live.Map(polite: NSAccessibilityPriorityLevel.Medium, assertive: NSAccessibilityPriorityLevel.High));
        using NSDictionary details = NSDictionary.FromObjectsAndKeys([text, priority],
            [NSAccessibilityNotificationUserInfoKeys.AnnouncementKey, NSAccessibilityNotificationUserInfoKeys.PriorityKey]);
        NSAccessibility.PostNotification(Optional<NSObject>(pane.Window).IfNone(pane), NSView.AnnouncementRequestedNotification, details);
        return unit;
    }
}
