using System.Runtime.Versioning;
using AppKit;
using CoreGraphics;
using Foundation;
using ObjCRuntime;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Input;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Eto.Accessibility;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal sealed class AppKitAccessibility : NSAccessibilityElement {

    // --- [STATE]

    private static readonly HashMap<string, Func<AppKitAccessibility, bool>> s_selectors =
        HashMap<string, Func<AppKitAccessibility, bool>>(
            ("accessibilityPerformPress", static peer => peer.Offers(Act.Press)),
            ("accessibilityPerformIncrement", static peer => peer.Offers(Act.Increment)),
            ("accessibilityPerformDecrement", static peer => peer.Offers(Act.Decrement)),
            ("accessibilityPerformShowMenu", static peer => peer.Offers(Act.ShowMenu)),
            ("accessibilityPerformCancel", static peer => peer.Offers(Act.Cancel)),
            ("accessibilityPerformConfirm", static peer => peer.Offers(Act.Confirm)),
            ("accessibilityPerformPick", static peer => peer.Selectable && peer.Offers(Act.Press)),
            ("accessibilityPerformDelete", static peer => peer.Offers(Act.Delete)),
            ("setAccessibilityValue:", static peer => peer._rangeWritable || peer._textWritable),
            ("setAccessibilityFocused:", static peer => peer._focusable),
            ("setAccessibilitySelectedTextRange:", static peer => peer.TextSelectable));

    private readonly NSView? _pane;
    private readonly Option<Key> _target;
    private readonly Func<InputEvent, bool> _sent;
    private Seq<Act> _actions;
    private Seq<NSObject> _children;
    private Func<int, int, Option<NSObject>> _cellAt = static (_, _) => None;
    private Option<TextSession> _activeSession;
    private Option<string> _textContent;
    private Option<SKRect> _visibleFrame;
    private CGRect _frame;
    private NSRange _selectedTextRange;
    private bool _rangeWritable;
    private bool _textWritable;
    private bool _secret;
    private bool _hasText;
    private bool _focusable;

    internal AppKitAccessibility(NSView pane, Key target, AccessRole role, Func<InputEvent, bool> sent)
        => (_pane, _target, Role, _sent) = (pane, Some(target), role, sent);

    internal AppKitAccessibility(NativeHandle handle) : base(handle) => _sent = static _ => false;

    private AccessRole Role { get; } = AccessRole.Group;

    private bool TextSelectable => _hasText && !_secret && AccessibilityEnabled;

    // --- [SPEECH]

    internal Unit Update(AccessibilityNode node, AppKitAccessibilityTree tree) {
        bool secret = node.Secret(tree.Entering);
        Option<AccessText> textPattern = node.TextPattern(tree.Entering);
        Option<AccessRange> rangePattern = node.RangePattern;
        Option<AccessValue> value = node.Value(tree.Entering);
        Option<TextSession> matchingSession = node.SessionFor(tree.Entering);
        Option<string> textContent = secret
            ? None
            : matchingSession.Map(static session => session.Selection.Text)
                || value.Bind(static held => held is AccessValue.Text spoken ? Some(spoken.Value) : None);
        (int selStart, int selEnd) = secret
            ? (0, 0)
            : matchingSession.Map(static session => session.Selection.Range)
                .IfNone(() => textPattern.Bind(static pattern => pattern.Selection).IfNone((0, 0)));

        Seq<NSObject> children = node.Children.Choose(tree.Element).Strict();
        (AccessibilityParent, _frame, _visibleFrame, _actions, _children, _activeSession, _textContent, _secret, _hasText) = (
            tree.Parent(node),
            new CGRect(node.Frame.Left, node.Frame.Top, node.Frame.Width, node.Frame.Height),
            node.VisibleFrame,
            node.Actions,
            children,
            matchingSession,
            textContent,
            secret,
            textPattern.IsSome || node.Role == AccessRole.TextBox);
        _selectedTextRange = new NSRange(selStart, int.Max(0, selEnd - selStart));

        (NSString role, Option<NSString> subrole) = RoleOf(node.Role, textPattern, secret);
        AccessibilityIdentifier = node.FullPath.ToString();
        AccessibilityRole = role.ToString();
        AccessibilitySubrole = subrole.Map(static held => held.ToString()).ValueUnsafe();
        AccessibilityLabel = node.Spoken.Label.ValueUnsafe();
        AccessibilityTitleUIElement = node.Spoken.LabelledBy.Bind(tree.Find).ValueUnsafe();
        AccessibilityServesAsTitleForUIElements = [.. tree.Titles(node.FullPath)];
        AccessibilityLinkedUIElements = [.. node.Spoken.Relations.ToSeq().Bind(static relations =>
            relations.Controls.ToSeq() + relations.DescribedBy.ToSeq() + relations.ErrorMessage.ToSeq() + relations.Owns).Choose(tree.Find).Distinct()];
        AccessibilitySharedFocusElements = [.. node.Spoken.Relations.Bind(static relations => relations.ActiveDescendant).Bind(tree.Find).ToSeq()];
        AccessibilityHelp = node.TextStatus(node.Spoken.Help).ValueUnsafe();
        AccessibilityRequired = node.Spoken.Validation.Exists(static validation => validation.Required);
        AccessibilityEnabled = !node.Phase.Has(StyleState.Disabled);
        base.AccessibilityFocused = node.Phase.Has(StyleState.Focused);
        bool selected = node.IsSelected;
        AccessibilitySelected = selected;
        AccessibilityHidden = node.VisibleFrame.IsNone;
        AccessibilityModal = node.Role == AccessRole.Dialog;

        _rangeWritable = AccessibilityEnabled && rangePattern.Exists(static range => range.Settable);
        _textWritable = AccessibilityEnabled && !secret && textPattern.Exists(static text => text.Editable && !text.ReadOnly);
        _focusable = AccessibilityEnabled && !node.Actions.IsEmpty;

        Option<string> valueDescription = secret
            ? None
            : rangePattern.Bind(static range => range.Description)
                || value.Map(held => held.Spoken(tree.Format))
                || node.Spoken.StatusText;
        AccessibilityValueDescription = valueDescription.ValueUnsafe();
        base.AccessibilityValue = secret
            ? null
            : (node.Role == AccessRole.CheckBox || node.Role == AccessRole.Switch || node.Role == AccessRole.Radio || node.Role == AccessRole.Tab)
                ? node.Phase.Has(StyleState.Mixed) ? NSNumber.FromInt32(2) : NSNumber.FromBoolean(selected)
                : (rangePattern.Map<NSObject>(static held => NSNumber.FromDouble(held.Value))
                    || (textContent || valueDescription || node.Spoken.Label.Filter(_ => node.Role == AccessRole.Text)).Map<NSObject>(static spoken => new NSString(spoken))).ValueUnsafe();
        AccessibilityMinValue = rangePattern.Map<NSObject>(static held => NSNumber.FromDouble(held.Min)).ValueUnsafe();
        AccessibilityMaxValue = rangePattern.Map<NSObject>(static held => NSNumber.FromDouble(held.Max)).ValueUnsafe();
        AccessibilityExpanded = node.Spoken.Expanded.IfNone(noneValue: false);
        AccessibilityDisclosed = node.Spoken.Expanded.IfNone(noneValue: false);
        AccessibilityDisclosureLevel = node.Spoken.Collection.Bind(static collection => collection.Level).IfNone(0);
        AccessibilityIndex = node.Spoken.Collection.Bind(static collection => collection.PositionInSet).Map(static pos => (nint)int.Max(0, pos - 1)).IfNone(0);
        AccessibilityOrientation = node.Spoken.Orientation
            .Map(static along => along.Map(horizontal: NSAccessibilityOrientation.Horizontal, vertical: NSAccessibilityOrientation.Vertical))
            .IfNone(NSAccessibilityOrientation.Unknown);
        AccessibilityPlaceholderValue = textPattern.Bind(static pattern => pattern.Placeholder).ValueUnsafe();

        if (_hasText) {
            AccessibilityNumberOfCharacters = textContent.Map(static text => text.Length).IfNone(0);
            AccessibilitySelectedText = textContent.Map(text => SelectedSubstring(text, _selectedTextRange)).ValueUnsafe();
            base.AccessibilitySelectedTextRange = _selectedTextRange;
            AccessibilitySelectedTextRanges = [NSValue.FromRange(_selectedTextRange)];
            AccessibilityInsertionPointLineNumber = secret
                ? 0
                : matchingSession.Bind(static session => session.Geometry.Map(geo => (nint)geo.CaretAt(session.Selection.Range.End, session.Selection.Affinity).Line)).IfNone(0);
        }

        node.Spoken.Grid.Iter(grid => {
            AccessibilityRowCount = grid.RowCount.IfNone(node.Rows.Count);
            AccessibilityColumnCount = grid.ColumnCount.IfNone(0);
            grid.RowIndex.Iter(rowIndex => AccessibilityRowIndexRange = new NSRange(rowIndex, int.Max(1, grid.RowSpan)));
            grid.ColumnIndex.Iter(colIndex => AccessibilityColumnIndexRange = new NSRange(colIndex, int.Max(1, grid.ColumnSpan)));
        });
        if (node.Role == AccessRole.Grid) {
            AccessibilityRows = [.. node.Rows.Choose(tree.Element)];
            AccessibilityVisibleRows = [.. node.Rows.Filter(static row => row.VisibleFrame.IsSome).Choose(tree.Element)];
            AccessibilitySelectedRows = [.. node.Rows.Filter(static row => row.IsSelected).Choose(tree.Element)];
            AccessibilityColumnHeaderUIElements = [.. node.Headers(static cell => cell.RowIndex).Choose(tree.Element)];
            AccessibilityRowHeaderUIElements = [.. node.Headers(static cell => cell.ColumnIndex).Choose(tree.Element)];
        }

        _cellAt = node.Role == AccessRole.Grid ? (column, row) => node.Cell(row, column).Bind(tree.Element) : static (_, _) => None;
        Seq<NSObject> selectedChildren = node.Children.Filter(static child => child.IsSelected).Choose(tree.Element).Strict();
        if (node.IsCollection || !selectedChildren.IsEmpty) AccessibilitySelectedChildren = [.. selectedChildren];
        AccessibilityChildren = [.. children];
        AccessibilityChildrenInNavigationOrder = [.. tree.Ordered(node.Children)];
        AccessibilityCustomActions = AccessibilityEnabled
            ? [.. node.Actions.Choose(act => Custom(act).Map(name => new NSAccessibilityCustomAction(name, () => Sent(act))))]
            : [];
        return unit;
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

    // --- [HIT_TESTING]

    internal Option<NSObject> HitTest(SKPoint panePoint, CGPoint screenPoint)
        => _visibleFrame.Exists(clip => clip.Contains(panePoint)) && _pane is { } pane
            ? AppKitAccessibilityTree.HitChildren(pane, _children, panePoint, screenPoint) || Some<NSObject>(this)
            : None;

    // --- [GEOMETRY_AND_PATTERNS]

    public override CGRect AccessibilityFrame => _pane is { Window: not null } pane ? NSAccessibility.GetFrameInView(pane, _frame) : CGRect.Empty;

    public override NSObject? AccessibilityValue {
        get => base.AccessibilityValue;
        set {
            if (_rangeWritable && value is NSNumber number) {
                ignore(_target.Exists(key => _sent(new InputEvent.Assign(key, number.DoubleValue))));
                return;
            }

            if (_textWritable && !_secret && value is NSString text)
                ignore(_target.Exists(key => _sent(new InputEvent.Assign(key, text.ToString()))));
        }
    }

    public override bool AccessibilityFocused {
        get => base.AccessibilityFocused;
        set => ignore(value && _focusable && _target.Exists(key => _sent(new InputEvent.FocusRequested(key))));
    }

    public override NSRange AccessibilitySelectedTextRange {
        get => _selectedTextRange;
        set => ignore(from key in _target
                      where TextSelectable
                      from text in _textContent
                      let range = ClampedRange(text.Length, value)
                      select _sent(new InputEvent.SelectText(key, range.Start, range.End)));
    }

    public override NSRange AccessibilityVisibleCharacterRange {
        get => _visibleFrame.Map(viewport => _activeSession.Map(session => {
            Seq<(int Start, int End)> visible = session.VisibleText(viewport).Strict();
            return (from first in visible.Head
                    from last in visible.Last
                    select new NSRange(first.Start, last.End - first.Start)).IfNone(new NSRange(0, 0));
        }).IfNone(() => new NSRange(0, _textContent.Map(static text => text.Length).IfNone(0)))).IfNone(new NSRange(0, 0));
        set => base.AccessibilityVisibleCharacterRange = value;
    }

    public override string? GetAccessibilityString(NSRange range)
        => _secret ? null : _textContent.Map(text => SelectedSubstring(text, range)).ValueUnsafe();

    public override NSAttributedString? GetAccessibilityAttributedString(NSRange range)
        => GetAccessibilityString(range) is { } text ? new NSAttributedString(text) : null;

    public override CGRect GetAccessibilityFrame(NSRange range)
        => (_secret || _pane is not { Window: not null } pane)
            ? CGRect.Empty
            : _activeSession.Map(session => {
                (int start, int end) = ClampedRange(session.Selection.Length, range);
                SKRect rect = session.Geometry.Map(geo => geo.FirstVisualLine(start, end)).IfNone(() => session.Bounds(start, end));
                return NSAccessibility.GetFrameInView(pane, new CGRect(rect.Left, rect.Top, rect.Width, rect.Height));
            }).IfNone(AccessibilityFrame);

    public override nint GetAccessibilityLine(nint index)
        => _secret
            ? 0
            : _activeSession.Bind(session => session.Geometry.Map(geo =>
                (nint)geo.CaretAt(int.Clamp((int)index, 0, session.Selection.Length), session.Selection.Affinity).Line)).IfNone(0);

    public override NSRange GetAccessibilityRangeForLine(nint line)
        => _textContent.Map(text => _activeSession.Bind(static session => session.Geometry)
            .Map(geometry => LineRange(text, geometry, nint.Max(0, line), 0).Run())
            .IfNone(new NSRange(0, text.Length))).IfNone(new NSRange(0, 0));

    private static Trampoline<NSRange> LineRange(string text, TextGeometry geometry, nint remaining, int offset) {
        (int start, int end) = geometry.LineRange(offset);
        return remaining is 0 || end >= text.Length
            ? Trampoline.Pure(new NSRange(start, int.Max(0, end - start)))
            : Trampoline.More(() => LineRange(text, geometry, remaining - 1, text[end] is '\n' ? end + 1 : int.Max(offset + 1, end)));
    }

    public override NSRange GetAccessibilityRange(CGPoint point)
        => (_secret || _pane is not { Window: { } window } pane)
            ? new NSRange(0, 0)
            : _activeSession.Bind(session => session.Geometry.Bind(geo => {
                CGPoint local = pane.ConvertPointFromView(window.ConvertPointFromScreen(point), aView: null);
                return geo.CharacterIndexAt(new SKPoint((float)local.X, (float)local.Y))
                    .Map(index => new NSRange(index, index < session.Selection.Length ? 1 : 0));
            })).IfNone(new NSRange(0, 0));

    public override NSRange GetAccessibilityRange(nint index)
        => _secret
            ? new NSRange(0, 0)
            : _activeSession.Bind(session => session.Geometry.Map(geo => {
                (int start, int end) = geo.WordRange(int.Clamp((int)index, 0, session.Selection.Length));
                return new NSRange(start, int.Max(0, end - start));
            })).IfNone(new NSRange(0, 0));

    public override NSObject? GetAccessibilityCellForColumn(nint column, nint row)
        => _cellAt((int)column, (int)row).ValueUnsafe();

    private static (int Start, int End) ClampedRange(int length, NSRange range) {
        int start = (int)nint.Clamp(range.Location, 0, length);
        int count = (int)nint.Clamp(range.Length, 0, length - start);
        return (start, start + count);
    }

    private static string SelectedSubstring(string text, NSRange range) {
        (int start, int end) = ClampedRange(text.Length, range);
        return text[start..end];
    }

    private static Option<string> Custom(Act act)
        => act.Map<Option<string>>(
            press: None, confirm: None, cancel: None, showMenu: None, scrollToVisible: nameof(Act.ScrollToVisible), increment: None, decrement: None,
            reset: nameof(Act.Reset), delete: None, copy: nameof(Act.Copy), cut: nameof(Act.Cut), paste: nameof(Act.Paste), next: nameof(Act.Next), previous: nameof(Act.Previous),
            selectAll: nameof(Act.SelectAll), left: nameof(Act.Left), right: nameof(Act.Right), up: nameof(Act.Up), down: nameof(Act.Down), pageUp: nameof(Act.PageUp),
            pageDown: nameof(Act.PageDown), home: nameof(Act.Home), end: nameof(Act.End), top: nameof(Act.Top), bottom: nameof(Act.Bottom));

    // --- [NOTIFICATIONS]

    internal static Unit Posted(AccessibilityNotice notice, NSView pane, Func<Key, Option<NSObject>> element, Func<Key, Option<AccessibilityNode>> described)
        => notice switch {
            AccessibilityNotice.Announced announced => Announced(announced, pane),
            AccessibilityNotice.Changed changed => Changed(changed, element, described),
            AccessibilityNotice.FocusChanged focus => Notified(element(focus.Element), NSView.UIElementFocusedChangedNotification),
            AccessibilityNotice.LayoutChanged layout => Notified(element(layout.Element) || Some<NSObject>(pane), NSView.LayoutChangedNotification),
            AccessibilityNotice.Detent(_, var kind) => Optional(NSHapticFeedbackManager.DefaultPerformer).Iter(performer =>
                performer.PerformFeedback(kind.Map(alignment: NSHapticFeedbackPattern.Alignment, limit: NSHapticFeedbackPattern.LevelChange), NSHapticFeedbackPerformanceTime.Now)),
        };

    private static Unit Changed(AccessibilityNotice.Changed changed, Func<Key, Option<NSObject>> element, Func<Key, Option<AccessibilityNode>> described) {
        Option<NSObject> target = element(changed.Element);
        if (target.IsNone) return unit;
        Option<AccessibilityNode> node = described(changed.Element);
        AccessChangeKind details = changed.Details;
        if (details is AccessChangeKind.None) {
            return Notified(target, changed.Change.Map(
                value: NSView.ValueChangedNotification,
                selection: SelectionNotification(node)));
        }

        Seq<NSString> notifications = Seq<(bool Emit, NSString Name)>(
                (details.HasFlag(AccessChangeKind.Label), NSView.TitleChangedNotification),
                (details.Includes(AccessChangeKind.Value | AccessChangeKind.Range | AccessChangeKind.Text | AccessChangeKind.Validation | AccessChangeKind.Live),
                    NSView.ValueChangedNotification),
                (details.HasFlag(AccessChangeKind.Selection), SelectionNotification(node)),
                (details.HasFlag(AccessChangeKind.Expanded),
                    node.Bind(static held => held.Spoken.Expanded).IfNone(noneValue: false) ? NSView.RowExpandedNotification : NSView.RowCollapsedNotification),
                (details.HasFlag(AccessChangeKind.Grid), NSView.RowCountChangedNotification),
                (details.Includes(AccessChangeKind.Structure | AccessChangeKind.Geometry | AccessChangeKind.Role), NSView.LayoutChangedNotification))
            .Filter(static row => row.Emit)
            .Map(static row => row.Name)
            .Distinct()
            .Strict();
        return notifications.IsEmpty
            ? Notified(target, changed.Change.Map(value: NSView.ValueChangedNotification, selection: SelectionNotification(node)))
            : notifications.Iter(name => ignore(Notified(target, name)));
    }

    private static NSString SelectionNotification(Option<AccessibilityNode> node)
        => node.Map(static held => held.Role switch {
            var role when role == AccessRole.TextBox => NSView.SelectedTextChangedNotification,
            var role when role == AccessRole.Grid || role == AccessRole.Tree => NSView.SelectedRowsChangedNotification,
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
        => s_selectors.Find(selector.Name).Map(allowed => allowed(this)).IfNone(() => base.IsAccessibilitySelectorAllowed(selector));

    private bool Selectable => Role == AccessRole.Radio || Role == AccessRole.Tab || Role == AccessRole.ListItem
        || Role == AccessRole.TreeItem || Role == AccessRole.GridCell || Role == AccessRole.MenuItem;

    private bool Offers(Act act) => AccessibilityEnabled && _actions.Exists(action => action == act);

    private bool Sent(Act act) => Offers(act) && _target.Exists(key => _sent(new InputEvent.Perform(act, new Target.Element(key))));

    public override bool AccessibilityPerformPress() => Sent(Act.Press);

    public override bool AccessibilityPerformIncrement() => Sent(Act.Increment);

    public override bool AccessibilityPerformDecrement() => Sent(Act.Decrement);

    public override bool AccessibilityPerformShowMenu() => Sent(Act.ShowMenu);

    public override bool AccessibilityPerformCancel() => Sent(Act.Cancel);

    public override bool AccessibilityPerformConfirm() => Sent(Act.Confirm);

    public override bool AccessibilityPerformPick() => Selectable && Sent(Act.Press);

    public override bool AccessibilityPerformDelete() => Sent(Act.Delete);
}
