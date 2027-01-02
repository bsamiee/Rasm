using Accessibility;
using AppKit;
using CoreGraphics;
using Foundation;
using ObjCRuntime;
using Rasm.Editing;
using Rasm.Editing.Quantities;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Figures;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rasm.Typography;
using SkiaSharp;

namespace Rasm.Skia.AppKit;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class AppKitAccessibility : NSAccessibilityElement, IAXChart {
    private static readonly HashMap<string, InputAction> s_actions = HashMap(
        ("accessibilityPerformPress", InputAction.Press), ("accessibilityPerformIncrement", InputAction.Increment),
        ("accessibilityPerformDecrement", InputAction.Decrement), ("accessibilityPerformShowMenu", InputAction.ShowMenu),
        ("accessibilityPerformCancel", InputAction.Cancel), ("accessibilityPerformConfirm", InputAction.Confirm),
        ("accessibilityPerformDelete", InputAction.Delete));

    private readonly Option<(AppKitAccessibilityTree Tree, Key Key)> _target;

    internal AppKitAccessibility(AppKitAccessibilityTree tree, Key target) {
        _target = (tree, target);
        AccessibilityElement = true;
    }

    internal AppKitAccessibility(NativeHandle handle) : base(handle) { }

    private Option<(AppKitAccessibilityTree Tree, AccessibilityNode Node)> Current
        => _target.Bind(target => target.Tree.Current(target.Key, this).Map(node => (target.Tree, node)));

    private Option<AccessibilityNode> Node => Current.Map(static current => current.Node);
    private Option<(AppKitAccessibilityTree Tree, NavigableText Text)> Readable
        => Current.Map(static held => (held.Tree, held.Node.Text(held.Tree.Entering)));
    private Option<NavigableText> Text => Readable.Map(static held => held.Text);

    internal void Update(AccessibilityNode node, AppKitAccessibilityTree tree) {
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
        AccessibilityHelp = AccessibilityProperties.Joined(properties.Description.ToSeq()
            + properties.StatusText.Filter(status => properties.Label != Some(status) && node.Text().Content != Some(status)).ToSeq(), distinct: true).ValueUnsafe();
        AccessibilityRequired = properties.Required;
        AccessibilityEnabled = node.Enabled;
        AccessibilityHidden = node.VisibleFrame.IsNone;
        AccessibilityModal = node.Role == Accessibility.AccessibilityRole.Dialog;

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
        NSObject[] children = [.. node.Children.Choose(tree.Element)];
        AccessibilityChildren = children;
        AccessibilityChildrenInNavigationOrder = AppKitAccessibilityTree.NavigationFor(children);
        AccessibilityCustomActions = node.Enabled
            ? [
                .. node.Actions.Filter(static act => !s_actions.Exists((_, standard) => standard == act))
                    .Map(act => new NSAccessibilityCustomAction(act.Label(tree.Tree.Format.Culture), () => Sent(act))),
                .. node.NamedActions.Map(action => new NSAccessibilityCustomAction(action.Name, () => Sent(action.Command))),
            ]
            : [];
        NSRange IndexRange(PhysicalAxis axis) => properties.Grid.Bind(grid => grid.Index(axis)
            .Map(index => new NSRange(index, grid.Span(axis)))).IfNone(default(NSRange));
    }

    private bool Sent(Func<AccessibilityNode, Option<InputEvent>> read) => Current.Exists(held => read(held.Node).Exists(held.Tree.Send));
    private bool Sent(AccessibilityAction action) => Sent(node => node.Act(action));
    private bool Edited(Func<NavigableText, Option<InputEvent>> read) => Readable.Exists(held => read(held.Text).Exists(held.Tree.Send));

    // --- [ATTRIBUTES]

    public override CGRect AccessibilityFrame => Current.Bind(static held => held.Tree.Pane.Screened(held.Node.Frame)).IfNone(CGRect.Empty);
    public override NSObject? AccessibilityMinValue => Ranged(static range => range.Min);
    public override NSObject? AccessibilityMaxValue => Ranged(static range => range.Max);
    public override string? AccessibilityValueDescription => Words.ValueUnsafe();

    public override NSObject? AccessibilityValue {
        get => Node.Filter(static node => node.Role.Toggleable || node.Role == Accessibility.AccessibilityRole.Radio || node.Role == Accessibility.AccessibilityRole.Tab)
                .Map<NSObject>(static node => NSNumber.FromInt32(node.Checked.Map(static on => on ? 1 : 0).IfNone(2))).ValueUnsafe()
            ?? Ranged(static range => range.Value) ?? Words.Map<NSObject>(static value => new NSString(value)).ValueUnsafe();
        set => ignore(value switch {
            NSNumber { DoubleValue: var number } => Sent(number),
            NSString content => Edited(text => text.Assign(content.ToString())),
            _ => false,
        });
    }

    public override bool AccessibilityFocused {
        get => Node.Exists(static node => node.Phase.Has(StyleState.Focused));
        set => ignore(value && Sent(InputAction.Focus));
    }

    public override bool AccessibilitySelected {
        get => Node.Exists(static node => node.Selected);
        set => ignore(Current.Exists(held => held.Tree.Tree.Select(held.Node.FullPath, value).Exists(held.Tree.Send)));
    }

    public AXChartDescriptor? AccessibilityChartDescriptor {
        get => Current.Bind(static held => held.Node.Properties.Chart.Map(chart =>
            Described(chart, held.Tree.Tree.Format, held.Tree.Pane.Screened(held.Node.Frame).IfNone(CGRect.Empty)))).ValueUnsafe();
        set => ignore(value);
    }

    private Option<string> Words => Readable.Bind(static held => held.Text.Spoken(held.Tree.Tree.Format));

    public override NSObject? GetAccessibilityCellForColumn(nint column, nint row)
        => column is >= 0 and <= int.MaxValue && row is >= 0 and <= int.MaxValue
            ? Current.Filter(static held => held.Node.HasGrid)
                .Bind(held => held.Node.CellAt((int)row, (int)column).Bind(held.Tree.Element)).ValueUnsafe()
            : null;

    private NSNumber? Ranged(Func<AccessibilityRange, double> read) => Node.Bind(static node => node.Properties.Range).Map(range => NSNumber.FromDouble(read(range))).ValueUnsafe();

    private static AXChartDescriptor Described(ChartDescription chart, QuantityFormat format, CGRect frame) {
        (PhysicalAxis along, Axis x, Option<string> name) = chart.Axes.Find(static held => held.Along == PhysicalAxis.Horizontal)
            .IfNone(() => (PhysicalAxis.Horizontal, new Axis.Continuous(AxisRange.Unit), Some(chart.Title)));
        IAXDataAxisDescriptor horizontal = x is Axis.Band band
            ? new AXCategoricalDataAxisDescriptor(Title(x, name), [.. band.Labels])
            : Numeric(x, name, chart.Gridlines.Find(along).IfNone([]));
        Option<AXNumericDataAxisDescriptor> vertical = chart.Axes.Find(static held => held.Along == PhysicalAxis.Vertical)
            .Map(held => Numeric(held.Axis, held.Title, chart.Gridlines.Find(held.Along).IfNone([])));
        Seq<(Samples Values, Option<Axis> Scale)> colors = chart.Series.Choose(static series => series.Figure.Colors).Strict();
        Option<Axis> intensity = colors.Choose(static row => row.Scale).Head
            || colors.Fold(DataExtent.Empty, static (range, row) => range.Joined(row.Values.Extent)).Range.Map<Axis>(static range => new Axis.Continuous(range));
        return new(chart.Title, chart.Summary.ValueUnsafe(), horizontal, vertical.ValueUnsafe(),
            [.. intensity.Map(axis => Numeric(axis, None, [])).ToSeq()],
            [.. chart.Series.Map(series => new AXDataSeriesDescriptor(series.Label, series.Figure.Continuous,
                [.. series.Figure.Tabular(series.Plane, format).Map(row => new AXDataPoint(
                    x is Axis.Band ? AXDataPointValue.CreateValueWithCategory(x.Spoken(row.Datum.Value.X, format)) : AXDataPointValue.CreateValueWithNumber(row.Datum.Value.X),
                    AXDataPointValue.CreateValueWithNumber(row.Datum.Value.Y), [.. row.Datum.Intensity.Map(static value => AXDataPointValue.CreateValueWithNumber(value)).ToSeq()], row.Formatted))]))]) {
            ContentFrame = frame,
            ContentDirection = (chart.Series.Head.Exists(static series => series.Plane is PlotPlane.Polar), x.Domain.Span < 0f) switch {
                (true, false) => AXChartDescriptorContentDirection.RadialCounterClockwise,
                (true, true) => AXChartDescriptorContentDirection.RadialClockwise,
                (false, false) => AXChartDescriptorContentDirection.LeftToRight,
                (false, true) => AXChartDescriptorContentDirection.RightToLeft,
            },
        };

        string Title(Axis axis, Option<string> title)
            => (title || axis.Name || axis.Unit).IfNone(() => $"{axis.Spoken(axis.Domain.Low, format)} – {axis.Spoken(axis.Domain.High, format)}");
        AXNumericDataAxisDescriptor Numeric(Axis axis, Option<string> title, Seq<float> grid)
            => new(Title(axis, title), axis.Domain.Low, axis.Domain.High, [.. grid.Map(static at => NSNumber.FromFloat(at))], value => new NSString(axis.Spoken((float)value, format)));
    }

    // --- [TEXT]

    public override nint AccessibilityNumberOfCharacters => Text.Map(static text => (nint)text.Length).IfNone(0);
    public override nint AccessibilityInsertionPointLineNumber => Text.Bind(static text => text.Selection.Map(selection => Line(text, selection.Focus))).IfNone(0);

    public override string? AccessibilitySelectedText {
        get => Text.Filter(static text => text.Navigable).Bind(static text =>
            text.Content.Map(content => content[text.SelectedRange.Start..text.SelectedRange.End])).ValueUnsafe();
        set => ignore(value is not null && Edited(text => text.Insert(value)));
    }

    public override NSValue[]? AccessibilitySelectedTextRanges {
        get => Text.Filter(static text => text.Navigable && text.Content.IsSome)
            .Map<NSValue[]>(static text => [NSValue.FromRange(AppKitInput.CocoaRange(text.SelectedRange))]).IfNone([]);
        set => ignore(value is [var single] && Selected(single.RangeValue));
    }

    public override NSRange AccessibilitySelectedTextRange {
        get => Text.Map(static text => AppKitInput.CocoaRange(text.SelectedRange)).IfNone(default(NSRange));
        set => ignore(Selected(value));
    }

    public override NSRange AccessibilityVisibleCharacterRange
        => Text.Map(static text => text.VisibleRanges).Bind(static ranges => from first in ranges.Head
                                                                             from last in ranges.Last
                                                                             select AppKitInput.CocoaRange((first.Start, last.End))).IfNone(default(NSRange));

    public override string? GetAccessibilityString(NSRange range)
        => (from content in Text.Bind(static text => text.Content)
            from span in range.Within(content)
            select content[span.Start..span.End]).ValueUnsafe();

    public override NSAttributedString? GetAccessibilityAttributedString(NSRange range)
        => GetAccessibilityString(range) is { } text ? new NSAttributedString(text) : null;

    public override CGRect GetAccessibilityFrame(NSRange range)
        => (from held in Readable
            from content in held.Text.Content
            from span in range.Within(content)
            let rects = held.Text.Rectangles(span)
            from first in rects.Head
            from screen in held.Tree.Pane.Screened(rects.Tail.Fold(first, SKRect.Union))
            select screen).IfNone(CGRect.Empty);

    public override nint GetAccessibilityLine(nint index)
        => Text.Map(text => Line(text, (int)nint.Clamp(index, 0, text.Length))).IfNone(0);

    public override NSRange GetAccessibilityRangeForLine(nint line)
        => line is >= 0 and <= int.MaxValue
            ? Text.Bind(text => text.Geometry.Filter(static geometry => !geometry.VisualLines.IsEmpty)
                .Match(Some: geometry => geometry.VisualLines.At((int)line).Map(static row => AppKitInput.CocoaRange((row.Start, row.End))),
                    None: () => text.Content.Filter(_ => line == 0).Map(static content => new NSRange(0, content.Length))))
                .IfNone(new NSRange(NSRange.NotFound, 0))
            : new NSRange(NSRange.NotFound, 0);

    public override NSRange GetAccessibilityRange(CGPoint point)
        => (from held in Readable
            from local in held.Tree.Pane.Located(point)
            from index in held.Text.Geometry.Bind(geometry => geometry.CharacterAt(local))
            select AppKitInput.CocoaRange(held.Text.Character(index))).IfNone(default(NSRange));

    public override NSRange GetAccessibilityRange(nint index)
        => Text.Map(text => AppKitInput.CocoaRange(text.Character(int.CreateSaturating(index)))).IfNone(default(NSRange));

    private static nint Line(NavigableText text, int offset)
        => text.Geometry.Map(geometry => (nint)geometry.CaretAt(offset, text.Selection.Filter(selection => selection.Focus == offset)
            .Map(static selection => selection.Affinity).IfNone(CaretAffinity.Leading)).Line).IfNone(0);
    private bool Selected(NSRange range) => Edited(text => text.Content.Bind(content => range.Within(content)).Bind(span => text.Select(span)));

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
    public override bool AccessibilityPerformPick() => Sent(static node => node.Role.Selectable ? node.Act(InputAction.Press) : None);
    public override bool AccessibilityPerformDelete() => Sent(InputAction.Delete);
}

internal sealed class AppKitAccessibilityTree(NSView pane, Func<InputEvent, bool> send) {
    private static readonly Seq<(AccessibilityChangeKind When, Func<Option<AccessibilityNode>, NSString> Name)> s_notifications = [
        (AccessibilityChangeKind.Label, static _ => NSView.TitleChangedNotification),
        (AccessibilityChangeKind.Value | AccessibilityChangeKind.Range | AccessibilityChangeKind.Text | AccessibilityChangeKind.Validation | AccessibilityChangeKind.Live,
            static _ => NSView.ValueChangedNotification),
        (AccessibilityChangeKind.Selection, static node => node.Map(static held => held switch {
            { Properties.Secret: false, HasText: true } => NSView.SelectedTextChangedNotification,
            _ when held.Role == AccessibilityRole.Tree || !Rows(held).IsEmpty => NSView.SelectedRowsChangedNotification,
            { HasGrid: true } => NSView.SelectedCellsChangedNotification,
            _ => NSView.SelectedChildrenChangedNotification,
        }).IfNone(NSView.SelectedChildrenChangedNotification)),
        (AccessibilityChangeKind.Expanded, static node => node.Exists(static held => held.Properties.Expanded.Exists(identity))
            ? NSView.RowExpandedNotification : NSView.RowCollapsedNotification),
        (AccessibilityChangeKind.Grid, static _ => NSView.RowCountChangedNotification),
        (AccessibilityChangeKind.Structure | AccessibilityChangeKind.Geometry | AccessibilityChangeKind.Role, static _ => NSView.LayoutChangedNotification),
    ];

    private AccessibilityPeers<AppKitAccessibility, NSView> _elements = new();

    internal NSView Pane { get; } = pane;
    internal Func<InputEvent, bool> Send { get; } = send;
    internal Option<TextSession> Entering { get; private set; }

    internal AccessibilityTree Tree => _elements.Tree;
    internal NSObject[] Children => [.. Tree.Roots.Choose(Element)];
    internal Option<NSObject> Focused => FocusedNode.Bind(FocusFor);

    internal Option<AccessibilityNode> FocusedNode
        => Entering.Bind(session => Tree.Find(session.Field)) || Tree.Flattened.Find(static node => node.Phase.Has(StyleState.Focused));

    // --- [ELEMENTS]

    private Option<NSObject> FocusFor(AccessibilityNode node) => node.Properties.ActiveDescendant.Bind(Find) || Element(node);
    internal static NSAccessibilityElement[]? NavigationFor(NSObject[] children)
        => System.Array.Exists(children, static child => child is NSView) ? null : [.. children.OfType<NSAccessibilityElement>()];

    internal Option<NSObject> Element(AccessibilityNode node)
        => _elements.Control(node).Map(static NSObject (view) => view)
            || _elements.Peers.Find(node.FullPath).Map(static NSObject (element) => element);

    internal Option<NSObject> Find(Key key) => Tree.Find(key).Bind(Element);
    internal Option<AccessibilityNode> Current(Key path, AppKitAccessibility peer) => _elements.Current(path, peer);
    internal NSObject Parent(AccessibilityNode node) => Tree.ParentOf(node.FullPath).Bind(Element).IfNone(Pane);

    // --- [PUBLISHING]

    internal Unit Published(AccessibilityTree tree, Seq<AccessibilityNotice> notices, Option<TextSession> entering, HashMap<Key, NSView> controls) {
        Entering = entering;
        _elements.Reconciled(tree, controls, static _ => true, key => new AppKitAccessibility(this, key)).Iter(held => {
            _elements = held.Next;
            held.Retired.Iter(static peer => peer.Dispose());
            held.Next.Peers.Iter((key, peer) => tree.FindByPath(key).Iter(node => peer.Update(node, this)));
        });

        return notices.Iter(notice => ignore(Posted(notice)));
    }

    internal Unit Clear() => Published(AccessibilityTree.Empty, [], None, []);

    // --- [COORDINATES]

    internal Option<NSObject> HitTest(CGPoint point)
        => Pane.Located(point).Bind(local => Tree.HitTest(local, eligible: node => _elements.Control(node)
            .ForAll(view => !view.IsHiddenOrHasHiddenAncestor && view.Bounds.Contains(view.ConvertPointFromView(new CGPoint(local.X, local.Y), Pane)))))
            .Bind(Element).Map(element => element is NSView view ? view.GetAccessibilityHitTest(point) ?? view : element);

    // --- [ROLES]

    internal static (NSString Role, Option<NSString> Subrole) RoleOf(AccessibilityNode node)
        => node.Role.Map<Func<AccessibilityProperties, (NSString Role, Option<NSString> Subrole)>>(
            text: static _ => (NSAccessibilityRoles.StaticTextRole, None),
            image: static _ => (NSAccessibilityRoles.ImageRole, None),
            heading: static _ => (NSAccessibilityRoles.HeadingRole, None),
            link: static _ => (NSAccessibilityRoles.LinkRole, None),
            button: static _ => (NSAccessibilityRoles.ButtonRole, None),
            menuButton: static _ => (NSAccessibilityRoles.MenuButtonRole, None),
            popUpButton: static _ => (NSAccessibilityRoles.PopUpButtonRole, None),
            disclosure: static _ => (NSAccessibilityRoles.DisclosureTriangleRole, None),
            checkBox: static _ => (NSAccessibilityRoles.CheckBoxRole, None),
            @switch: static _ => (NSAccessibilityRoles.CheckBoxRole, NSAccessibilitySubroles.SwitchSubrole),
            radio: static _ => (NSAccessibilityRoles.RadioButtonRole, None),
            tab: static _ => (NSAccessibilityRoles.RadioButtonRole, NSAccessibilitySubroles.TabButtonSubrole),
            listItem: static _ => (NSAccessibilityRoles.GroupRole, None),
            treeItem: static _ => (NSAccessibilityRoles.RowRole, NSAccessibilitySubroles.OutlineRowSubrole),
            gridCell: static _ => (NSAccessibilityRoles.CellRole, None),
            menuItem: static _ => (NSAccessibilityRoles.MenuItemRole, None),
            slider: static _ => (NSAccessibilityRoles.SliderRole, None),
            handle: static _ => (NSAccessibilityRoles.HandleRole, None),
            separator: static _ => (NSAccessibilityRoles.SplitterRole, None),
            textBox: static properties => (properties.MultiLine ? NSAccessibilityRoles.TextAreaRole : NSAccessibilityRoles.TextFieldRole,
                properties.Secret ? Some(NSAccessibilitySubroles.SecureTextFieldSubrole) : None),
            comboBox: static _ => (NSAccessibilityRoles.ComboBoxRole, None),
            progressBar: static _ => (NSAccessibilityRoles.ProgressIndicatorRole, None),
            group: static _ => (NSAccessibilityRoles.GroupRole, None),
            scrollArea: static _ => (NSAccessibilityRoles.ScrollAreaRole, None),
            status: static _ => (NSAccessibilityRoles.StaticTextRole, None),
            dialog: static _ => (NSAccessibilityRoles.GroupRole, NSAccessibilitySubroles.DialogSubrole),
            popover: static _ => (NSAccessibilityRoles.PopoverRole, None),
            tooltip: static _ => (NSAccessibilityRoles.HelpTagRole, None),
            toolbar: static _ => (NSAccessibilityRoles.ToolbarRole, None),
            radioGroup: static _ => (NSAccessibilityRoles.RadioGroupRole, None),
            tabList: static _ => (NSAccessibilityRoles.TabGroupRole, None),
            list: static _ => (NSAccessibilityRoles.ListRole, None),
            tree: static _ => (NSAccessibilityRoles.OutlineRole, None),
            row: static _ => (NSAccessibilityRoles.RowRole, NSAccessibilitySubroles.TableRowSubrole),
            grid: static _ => (NSAccessibilityRoles.TableRole, None),
            menu: static _ => (NSAccessibilityRoles.MenuRole, None))(node.Properties);

    internal static Seq<AccessibilityNode> Rows(AccessibilityNode node) => node.HasGrid ? node.GridRows : node.Role == AccessibilityRole.Tree ? node.Items : [];

    // --- [NOTIFICATIONS]

    private Unit Posted(AccessibilityNotice notice)
        => notice switch {
            AccessibilityNotice.Announced(_, var words, var live) => Pane.Announced(words, live),
            AccessibilityNotice.FocusChanged focus => Tree.Find(focus.Element).Bind(FocusFor)
                .Iter(static element => NSAccessibility.PostNotification(element, NSView.UIElementFocusedChangedNotification)),
            AccessibilityNotice.Changed(var element, var details) => Changed(element.Bind(Tree.Find), details),
        };

    private Unit Changed(Option<AccessibilityNode> node, AccessibilityChangeKind details) {
        Seq<NSString> names = s_notifications.Filter(row => (details & row.When) is not AccessibilityChangeKind.None).Map(row => row.Name(node));
        return (names.IsEmpty ? Seq(NSView.ValueChangedNotification) : names).Iter(name => NSAccessibility.PostNotification(node.Bind(Element).IfNone(Pane), name));
    }
}
