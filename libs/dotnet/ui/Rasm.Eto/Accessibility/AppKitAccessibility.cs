using System.Runtime.Versioning;
using AppKit;
using CoreGraphics;
using Foundation;
using ObjCRuntime;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Input;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;
using SkiaSharp;

namespace Rasm.Eto.Accessibility;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal sealed class AppKitAccessibility : NSAccessibilityElement {

    // --- [STATE]

    private static readonly HashMap<string, Act> s_actions = HashMap(
        ("accessibilityPerformPress", Act.Press), ("accessibilityPerformIncrement", Act.Increment),
        ("accessibilityPerformDecrement", Act.Decrement), ("accessibilityPerformShowMenu", Act.ShowMenu),
        ("accessibilityPerformCancel", Act.Cancel), ("accessibilityPerformConfirm", Act.Confirm),
        ("accessibilityPerformDelete", Act.Delete));

    private static readonly Messages s_messages = Messages.Of(typeof(Act).Assembly);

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

    private Option<AccessibilityText> Text => Current.Map(static current => new AccessibilityText(current.Node, current.Tree.Entering));

    // --- [SPEECH]

    internal Unit Update(AccessibilityNode node, AppKitAccessibilityTree tree) {
        AccessibilityText text = new(node, tree.Entering);
        (NSString role, Option<NSString> subrole) = RoleOf(node.Role, text.Pattern, text.Secret);
        AccessibilityParent = tree.Parent(node);
        AccessibilityIdentifier = node.FullPath.ToString();
        AccessibilityRole = role.ToString();
        AccessibilitySubrole = subrole.Map(static held => held.ToString()).ValueUnsafe();
        AccessibilityLabel = node.Spoken.Label.ValueUnsafe();
        AccessibilityTitleUIElement = node.Spoken.LabelledBy.Bind(tree.Find).ValueUnsafe();
        AccessibilityServesAsTitleForUIElements = [.. tree.Tree.TitledBy(node.FullPath).Choose(tree.Element)];
        AccessibilityLinkedUIElements = [.. node.Spoken.Relations.ToSeq().Bind(static relations => relations.Linked).Choose(tree.Find)];
        AccessibilitySharedFocusElements = [.. node.Spoken.Relations.Bind(static relations => relations.ActiveDescendant).Bind(tree.Find).ToSeq()];
        AccessibilityHelp = node.Spoken.Status(node.Spoken.Help).ValueUnsafe();
        AccessibilityRequired = node.Spoken.Validation.Exists(static validation => validation.Required);
        AccessibilityEnabled = node.Enabled;
        AccessibilityHidden = node.VisibleFrame.IsNone;
        AccessibilityModal = node.Role == AccessRole.Dialog;

        bool expanded = node.Spoken.Expanded.Exists(static value => value);
        AccessibilityExpanded = expanded;
        AccessibilityDisclosed = expanded;
        AccessibilityDisclosureLevel = node.Spoken.Collection.Bind(static collection => collection.Level).Map(static level => int.Max(1, level) - 1).IfNone(0);
        AccessibilityIndex = node.Spoken.Collection.Bind(static collection => collection.PositionInSet).Map(static pos => (nint)(int.Max(1, pos) - 1)).IfNone(0);
        AccessibilityOrientation = node.Spoken.Orientation
            .Map(static along => along.Map(horizontal: NSAccessibilityOrientation.Horizontal, vertical: NSAccessibilityOrientation.Vertical))
            .IfNone(NSAccessibilityOrientation.Unknown);
        AccessibilityPlaceholderValue = text.Pattern.Bind(static pattern => pattern.Placeholder).ValueUnsafe();

        AccessibilityRowIndexRange = IndexRange(PhysicalAxis.Vertical);
        AccessibilityColumnIndexRange = IndexRange(PhysicalAxis.Horizontal);
        bool hasGrid = node.HasGrid;
        Seq<AccessibilityNode> rows = hasGrid ? node.GridRows : node.Role == AccessRole.Tree ? node.Items : [];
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
            ? [.. node.Actions.Filter(static act => !s_actions.Exists((_, standard) => standard == act))
                .Map(act => new NSAccessibilityCustomAction(s_messages.Localized(tree.Tree.Format.Culture, act.Name), () => Sent(act)))]
            : [];
        return unit;

        NSRange IndexRange(PhysicalAxis axis) => node.Spoken.Grid.Bind(grid => grid.Index(axis)
            .Map(index => new NSRange(index, grid.Span(axis)))).IfNone(default(NSRange));
    }

    private static (NSString Role, Option<NSString> Subrole) RoleOf(AccessRole role, Option<AccessText> text, bool secret)
        => role == AccessRole.TextBox
            ? (text.Exists(static pattern => pattern.MultiLine) ? NSAccessibilityRoles.TextAreaRole : NSAccessibilityRoles.TextFieldRole,
                secret ? Some(NSAccessibilitySubroles.SecureTextFieldSubrole) : None)
            : role.Map<(NSString Role, Option<NSString> Subrole)>(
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
                textBox: (NSAccessibilityRoles.TextFieldRole, None),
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

    // --- [GEOMETRY_AND_PATTERNS]

    public override CGRect AccessibilityFrame => Current.Map(static held => held.Tree.Screened(held.Node.Frame)).IfNone(CGRect.Empty);

    public override NSObject? AccessibilityMinValue {
        get => Current.Bind(static held => held.Node.RangeFor(held.Tree.Entering)).Map<NSObject>(static range => NSNumber.FromDouble(range.Min)).ValueUnsafe();
        set => base.AccessibilityMinValue = value;
    }

    public override NSObject? AccessibilityMaxValue {
        get => Current.Bind(static held => held.Node.RangeFor(held.Tree.Entering)).Map<NSObject>(static range => NSNumber.FromDouble(range.Max)).ValueUnsafe();
        set => base.AccessibilityMaxValue = value;
    }

    public override string? AccessibilityValueDescription {
        get => Current.Bind(static held => ValueDescription(held.Node, held.Tree)).ValueUnsafe();
        set => base.AccessibilityValueDescription = value;
    }

    private static Option<string> ValueDescription(AccessibilityNode node, AppKitAccessibilityTree tree)
        => node.Secret(tree.Entering) ? None
            : node.RangeFor(tree.Entering).Bind(static range => range.Description)
                || new AccessibilityText(node, tree.Entering).Value(tree.Tree.Format) || node.Spoken.StatusText;

    public override NSObject? AccessibilityValue {
        get => Current.Bind(static held => held.Node.Secret(held.Tree.Entering) ? None
            : (held.Node.Role.Toggleable || held.Node.Role == AccessRole.Radio || held.Node.Role == AccessRole.Tab)
                ? Some<NSObject>(held.Node.Phase.Has(StyleState.Mixed) ? NSNumber.FromInt32(2) : NSNumber.FromBoolean(held.Node.Selected))
                : held.Node.RangeFor(held.Tree.Entering).Map<NSObject>(static range => NSNumber.FromDouble(range.Value))
                    || ValueDescription(held.Node, held.Tree).Map<NSObject>(static value => new NSString(value))).ValueUnsafe();
        set => ignore(Current.Exists(held => value switch {
            NSNumber { DoubleValue: var number } when held.Node.WritableRange(held.Tree.Entering).Exists(range => range.Accepts(number))
                => held.Tree.Send(new InputEvent.Assign(held.Node.FullPath, number)),
            NSString content when new AccessibilityText(held.Node, held.Tree.Entering).Writable
                => held.Tree.Send(new InputEvent.Assign(held.Node.FullPath, content.ToString())),
            _ => false,
        }));
    }

    public override bool AccessibilityFocused {
        get => Current.Exists(static held => held.Node.Phase.Has(StyleState.Focused));
        set => ignore(value && Current.Exists(static held => held.Node.Focusable && held.Tree.Send(new InputEvent.FocusRequested(held.Node.FullPath))));
    }

    public override bool AccessibilitySelected {
        get => Current.Exists(static held => held.Node.Selected);
        set => ignore(Current.Exists(held => {
            Option<AccessibilityNode> owner = held.Tree.Tree.SelectionOwner(held.Node.FullPath);
            return held.Node.CanSelect && held.Node.Selected != value && (value || owner.ForAll(static item => !item.SelectionRequired || item.SelectedCount > 1))
                && held.Tree.Send(new InputEvent.Assign(held.Node.FullPath, value
                    ? owner.Exists(static item => item.MultipleSelection) ? SelectionChange.Include : SelectionChange.Replace
                    : SelectionChange.Exclude));
        }));
    }

    public override nint AccessibilityNumberOfCharacters {
        get => Text.Map(static text => (nint)text.Length).IfNone(0);
        set => base.AccessibilityNumberOfCharacters = value;
    }

    public override string? AccessibilitySelectedText {
        get => Text.Filter(static text => text.Pattern.IsSome).Bind(static text =>
            text.Content.Map(content => content[text.Selection.Start..text.Selection.End])).ValueUnsafe();
        set => ignore(value is not null && Current.Exists(held => {
            AccessibilityText text = new(held.Node, held.Tree.Entering);
            return text.Writable && text.Session.Exists(session => held.Tree.Send(new InputEvent.Inserted(value) {
                Field = session.Field,
                Revision = session.Revision,
            }));
        }));
    }

    public override NSValue[]? AccessibilitySelectedTextRanges {
        get => Text.Filter(static text => text.Pattern.IsSome && text.Content.IsSome)
            .Map<NSValue[]>(static text => [NSValue.FromRange(CocoaRange(text.Selection))]).IfNone([]);
        set => ignore(value is [var single] && Selected(single.RangeValue));
    }

    public override nint AccessibilityInsertionPointLineNumber {
        get => Text.Bind(static text => text.Session.Bind(static session => session.Geometry.Map(geometry =>
            (nint)geometry.CaretAt(session.Selection.Focus, session.Selection.Affinity).Line))).IfNone(0);
        set => base.AccessibilityInsertionPointLineNumber = value;
    }

    public override NSRange AccessibilitySelectedTextRange {
        get => Text.Map(static text => CocoaRange(text.Selection)).IfNone(default(NSRange));
        set => ignore(Selected(value));
    }

    private bool Selected(NSRange range)
        => Current.Exists(held => {
            AccessibilityText text = new(held.Node, held.Tree.Entering);
            return text.Select(ClampedRange(text.Length, range)).Exists(held.Tree.Send);
        });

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
            AccessibilityText text = new(held.Node, held.Tree.Entering);
            return text.Content.Map(content => {
                Seq<SKRect> rects = text.Rectangles(ClampedRange(content.Length, range));
                return rects.Head.Map(first => held.Tree.Screened(rects.Tail.Fold(first, SKRect.Union))).IfNone(CGRect.Empty);
            });
        }).IfNone(CGRect.Empty);

    public override nint GetAccessibilityLine(nint index)
        => Text.Bind(text => text.Session.Bind(session => session.Geometry.Map(geometry =>
            (nint)geometry.CaretAt((int)nint.Clamp(index, 0, session.Selection.Length),
                index == session.Selection.Focus ? session.Selection.Affinity : CaretAffinity.Leading).Line))).IfNone(0);

    public override NSRange GetAccessibilityRangeForLine(nint line)
        => line is >= 0 and <= int.MaxValue
            ? Text.Bind(text => text.Geometry.Filter(static geometry => !geometry.VisualLines.IsEmpty)
                .Match(Some: geometry => geometry.VisualLines.At((int)line).Map(static row => CocoaRange((row.Start, row.End))),
                    None: () => text.Content.Filter(_ => line == 0).Map(static content => new NSRange(0, content.Length))))
                .IfNone(default(NSRange))
            : default;

    public override NSRange GetAccessibilityRange(CGPoint point)
        => (from held in Current
            let text = new AccessibilityText(held.Node, held.Tree.Entering)
            from local in held.Tree.LocalFromScreen(point)
            from index in text.Geometry.Bind(geometry => geometry.CharacterIndexAt(local))
            select CocoaRange(text.Character(index))).IfNone(default(NSRange));

    public override NSRange GetAccessibilityRange(nint index)
        => Text.Map(text => CocoaRange(text.Character(int.CreateSaturating(index)))).IfNone(default(NSRange));

    public override NSObject? GetAccessibilityCellForColumn(nint column, nint row)
        => column is >= 0 and <= int.MaxValue && row is >= 0 and <= int.MaxValue
            ? Current.Filter(static held => held.Node.HasGrid)
                .Bind(held => held.Node.CellAt((int)row, (int)column).Bind(held.Tree.Element)).ValueUnsafe()
            : null;

    private static (int Start, int End) ClampedRange(int length, NSRange range) {
        int start = (int)nint.Clamp(range.Location, 0, length);
        int count = (int)nint.Clamp(range.Length, 0, length - start);
        return (start, start + count);
    }

    private static NSRange CocoaRange((int Start, int End) span) => new(span.Start, span.End - span.Start);

    // --- [NOTIFICATIONS]

    internal static Unit Posted(AccessibilityNotice notice, NSView pane, AppKitAccessibilityTree tree)
        => notice switch {
            AccessibilityNotice.Announced announced => Announced(announced, pane),
            AccessibilityNotice.Changed changed => Changed(changed, tree),
            AccessibilityNotice.FocusChanged focus => Notified(tree.FocusFor(focus.Element), NSView.UIElementFocusedChangedNotification),
            AccessibilityNotice.LayoutChanged layout => Notified(tree.Find(layout.Element) || Some<NSObject>(pane), NSView.LayoutChangedNotification),
            AccessibilityNotice.Detent(_, var kind) => Optional(NSHapticFeedbackManager.DefaultPerformer).Iter(performer =>
                performer.PerformFeedback(kind.Map(alignment: NSHapticFeedbackPattern.Alignment, limit: NSHapticFeedbackPattern.LevelChange), NSHapticFeedbackPerformanceTime.Now)),
        };

    private static Unit Changed(AccessibilityNotice.Changed changed, AppKitAccessibilityTree tree) {
        Option<NSObject> target = tree.Find(changed.Element);
        Option<AccessibilityNode> node = tree.Tree.Find(changed.Element);
        AccessChangeKind details = changed.Details;
        Seq<NSString> notifications = Seq<(bool Emit, NSString Name)>(
                (details.HasFlag(AccessChangeKind.Label), NSView.TitleChangedNotification),
                (details.Includes(AccessChangeKind.Value | AccessChangeKind.Range | AccessChangeKind.Text | AccessChangeKind.Validation | AccessChangeKind.Live),
                    NSView.ValueChangedNotification),
                (details.HasFlag(AccessChangeKind.Selection), SelectionNotification(node, tree.Entering)),
                (details.HasFlag(AccessChangeKind.Expanded),
                    node.Bind(static held => held.Spoken.Expanded).IfNone(noneValue: false) ? NSView.RowExpandedNotification : NSView.RowCollapsedNotification),
                (details.HasFlag(AccessChangeKind.Grid), NSView.RowCountChangedNotification),
                (details.Includes(AccessChangeKind.Structure | AccessChangeKind.Geometry | AccessChangeKind.Role), NSView.LayoutChangedNotification))
            .Filter(static row => row.Emit)
            .Map(static row => row.Name)
            .Distinct()
            .Strict();
        return notifications.IsEmpty
            ? Notified(target, NSView.ValueChangedNotification)
            : notifications.Iter(name => ignore(Notified(target, name)));
    }

    private static NSString SelectionNotification(Option<AccessibilityNode> node, Option<TextSession> entering)
        => node.Map(held => held.Role switch {
            var role when !held.Secret(entering) && (held.Spoken.Text.IsSome || role == AccessRole.TextBox) => NSView.SelectedTextChangedNotification,
            var role when role == AccessRole.Tree || (held.HasGrid && !held.GridRows.IsEmpty) => NSView.SelectedRowsChangedNotification,
            _ when held.HasGrid => NSView.SelectedCellsChangedNotification,
            _ => NSView.SelectedChildrenChangedNotification,
        }).IfNone(NSView.SelectedChildrenChangedNotification);

    private static Unit Notified(Option<NSObject> target, NSString notification) => target.Iter(held => NSAccessibility.PostNotification(held, notification));

    private static Unit Announced(AccessibilityNotice.Announced announced, NSView pane) {
        using NSString text = new(announced.Text);
        NSNumber priority = NSNumber.FromInt64((long)(announced.Live.Interrupts ? NSAccessibilityPriorityLevel.High : NSAccessibilityPriorityLevel.Medium));
        using NSDictionary details = NSDictionary.FromObjectsAndKeys([text, priority],
            [NSAccessibilityNotificationUserInfoKeys.AnnouncementKey, NSAccessibilityNotificationUserInfoKeys.PriorityKey]);
        NSAccessibility.PostNotification(Optional<NSObject>(pane.Window).IfNone(pane), NSView.AnnouncementRequestedNotification, details);
        return unit;
    }

    // --- [ACTIONS]

    public override bool IsAccessibilitySelectorAllowed(Selector selector)
        => selector.Name switch {
            "accessibilityPerformPick" => Current.Exists(static held => held.Node.Role.Selectable && held.Node.Offers(Act.Press)),
            "setAccessibilityValue:" => Current.Exists(static held => held.Node.WritableRange(held.Tree.Entering).IsSome
                || new AccessibilityText(held.Node, held.Tree.Entering).Writable),
            "setAccessibilityFocused:" => Current.Exists(static held => held.Node.Focusable),
            "setAccessibilitySelected:" => Current.Exists(static held => held.Node.CanSelect),
            "setAccessibilitySelectedTextRange:" or "setAccessibilitySelectedTextRanges:" => Text.Exists(static text => text.Selectable),
            "setAccessibilitySelectedText:" => Text.Exists(static text => text.Writable && text.Session.IsSome),
            "accessibilityCellForColumn:row:" => Current.Exists(static held => held.Node.HasGrid),
            "accessibilitySelectedText" or "accessibilitySelectedTextRange" or "accessibilitySelectedTextRanges" or "accessibilityInsertionPointLineNumber"
                => Text.Exists(static text => text.Pattern.IsSome && text.Content.IsSome),
            "accessibilityNumberOfCharacters" or "accessibilityVisibleCharacterRange" or "accessibilityStringForRange:" or "accessibilityAttributedStringForRange:"
                or "accessibilityLineForIndex:" or "accessibilityRangeForLine:" or "accessibilityRangeForIndex:"
                => Text.Exists(static text => text.Content.IsSome),
            "accessibilityRangeForPosition:" or "accessibilityFrameForRange:" => Text.Exists(static text => text.Geometry.IsSome),
            "setAccessibilitySelectedChildren:" or "setAccessibilitySelectedRows:"
                or "setAccessibilitySelectedCells:"
                or "setAccessibilityVisibleCharacterRange:" or "setAccessibilityExpanded:" or "setAccessibilityDisclosed:"
                or "setAccessibilityValueDescription:" or "setAccessibilityMaxValue:" or "setAccessibilityMinValue:"
                or "setAccessibilityInsertionPointLineNumber:" or "setAccessibilityNumberOfCharacters:" => false,
            var name => s_actions.Find(name).Map(act => Current.Exists(held => held.Node.Offers(act)))
                .IfNone(() => base.IsAccessibilitySelectorAllowed(selector)),
        };

    private bool Sent(Act act, bool pick = false)
        => Current.Exists(held => (!pick || held.Node.Role.Selectable) && held.Node.Perform(act, held.Tree.Send));

    public override bool AccessibilityPerformPress() => Sent(Act.Press);

    public override bool AccessibilityPerformIncrement() => Sent(Act.Increment);

    public override bool AccessibilityPerformDecrement() => Sent(Act.Decrement);

    public override bool AccessibilityPerformShowMenu() => Sent(Act.ShowMenu);

    public override bool AccessibilityPerformCancel() => Sent(Act.Cancel);

    public override bool AccessibilityPerformConfirm() => Sent(Act.Confirm);

    public override bool AccessibilityPerformPick() => Sent(Act.Press, pick: true);

    public override bool AccessibilityPerformDelete() => Sent(Act.Delete);
}
