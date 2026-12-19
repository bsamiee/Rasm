using System.Runtime.Versioning;
using AppKit;
using CoreGraphics;
using Foundation;
using ObjCRuntime;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Input;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Eto.Input;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal sealed class AppKitAccessibility : NSAccessibilityElement {

    // --- [MODELS]

    internal sealed record Context(
        NSObject Parent,
        Seq<NSObject> Children,
        Seq<NSAccessibilityElement> NavigationChildren,
        Option<NSObject> Title,
        Seq<NSObject> Titles,
        Seq<NSObject> Linked,
        Seq<NSObject> SharedFocus,
        Seq<NSObject> SelectedChildren,
        Seq<NSObject> Rows,
        Seq<NSObject> VisibleRows,
        Seq<NSObject> SelectedRows,
        Seq<NSObject> ColumnHeaders,
        Seq<NSObject> RowHeaders,
        Func<int, int, Option<NSObject>> CellAt,
        Option<TextSession> Entering,
        QuantityFormat Format);

    // --- [STATE]

    private static readonly FrozenSet<string> s_guardedSelectors = FrozenSet.ToFrozenSet([
        "accessibilityPerformPress",
        "accessibilityPerformIncrement",
        "accessibilityPerformDecrement",
        "accessibilityPerformShowMenu",
        "accessibilityPerformCancel",
        "accessibilityPerformConfirm",
        "accessibilityPerformPick",
        "accessibilityPerformDelete",
        "setAccessibilityValue:",
        "setAccessibilityFocused:",
        "setAccessibilitySelectedTextRange:",
    ], StringComparer.Ordinal);

    private readonly NSView? _pane;
    private readonly Option<Key> _target;
    private readonly Func<InputEvent, bool> _sent;
    private AccessRole _role = AccessRole.Group;
    private Seq<Act> _actions;
    private Seq<NSObject> _children;
    private FrozenSet<string> _allowedSelectors = FrozenSet<string>.Empty;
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
        => (_pane, _target, _role, _sent) = (pane, Some(target), role, sent);

    internal AppKitAccessibility(NativeHandle handle) : base(handle) => _sent = static _ => false;

    internal AccessRole Role => _role;

    internal bool Matches(AccessRole role) => _role == role;

    // --- [SPEECH]

    internal Unit Voiced(AccessibilityNode node, Context context) {
        bool secret = node.Secret(context.Entering);
        Option<AccessText> textPattern = node.TextPattern(context.Entering);
        Option<AccessRange> rangePattern = node.RangePattern;
        Option<AccessValue> value = node.Value(context.Entering);
        Option<TextSession> matchingSession = context.Entering.Filter(session => session.Field == node.FullPath || session.Field == node.Key);
        Option<string> textContent = secret
            ? None
            : matchingSession.Map(static session => session.Selection.Text)
                || value.Bind(static held => held is AccessValue.Text spoken ? Some(spoken.Value) : None);
        (int selStart, int selEnd) = secret
            ? (0, 0)
            : matchingSession.Map(static session => session.Selection.Range)
                .IfNone(() => textPattern.Bind(static pattern => pattern.Selection).IfNone((0, 0)));

        (AccessibilityParent, _frame, _visibleFrame, _actions, _role, _children, _cellAt, _activeSession, _textContent, _secret, _hasText) = (
            context.Parent,
            new CGRect(node.Frame.Left, node.Frame.Top, node.Frame.Width, node.Frame.Height),
            node.VisibleFrame,
            node.Actions,
            node.Role,
            context.Children,
            context.CellAt,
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
        AccessibilityTitleUIElement = context.Title.ValueUnsafe();
        AccessibilityServesAsTitleForUIElements = [.. context.Titles];
        AccessibilityLinkedUIElements = [.. context.Linked];
        AccessibilitySharedFocusElements = [.. context.SharedFocus];
        AccessibilityHelp = HelpOf(node).ValueUnsafe();
        AccessibilityRequired = node.Spoken.Validation.Exists(static validation => validation.Required);
        AccessibilityEnabled = !node.Phase.Has(StyleState.Disabled);
        base.AccessibilityFocused = node.Phase.Has(StyleState.Focused);
        bool selected = node.Phase.Has(StyleState.Chosen) || node.Spoken.Collection.Exists(static collection => collection.Selected);
        AccessibilitySelected = selected;
        AccessibilityHidden = node.VisibleFrame.IsNone;
        AccessibilityModal = node.Role == AccessRole.Dialog;

        _rangeWritable = AccessibilityEnabled && rangePattern.Exists(static range => range.Settable);
        _textWritable = AccessibilityEnabled && !secret && textPattern.Exists(static text => text.Editable && !text.ReadOnly);
        _focusable = AccessibilityEnabled && !node.Actions.IsEmpty;

        Option<string> valueDescription = secret
            ? None
            : rangePattern.Bind(static range => range.Description)
                || value.Map(held => held.Spoken(context.Format))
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
            string current = textContent.IfNone("");
            AccessibilityNumberOfCharacters = secret ? 0 : current.Length;
            AccessibilitySelectedText = secret ? "" : SelectedSubstring(current, _selectedTextRange);
            base.AccessibilitySelectedTextRange = _selectedTextRange;
            AccessibilitySelectedTextRanges = [NSValue.FromRange(_selectedTextRange)];
            AccessibilityVisibleCharacterRange = secret ? new NSRange(0, 0) : new NSRange(0, current.Length);
            AccessibilityInsertionPointLineNumber = secret
                ? 0
                : matchingSession.Bind(static session => session.Geometry.Map(geo => (nint)geo.CaretAt(session.Selection.Range.End, session.Selection.Affinity).Line)).IfNone(0);
        }

        node.Spoken.Grid.Iter(grid => {
            AccessibilityRowCount = grid.RowCount.IfNone(context.Rows.Count);
            AccessibilityColumnCount = grid.ColumnCount.IfNone(0);
            grid.RowIndex.Iter(rowIndex => AccessibilityRowIndexRange = new NSRange(rowIndex, int.Max(1, grid.RowSpan)));
            grid.ColumnIndex.Iter(colIndex => AccessibilityColumnIndexRange = new NSRange(colIndex, int.Max(1, grid.ColumnSpan)));
        });
        if (node.Role == AccessRole.Grid) {
            AccessibilityRows = [.. context.Rows];
            AccessibilityVisibleRows = [.. context.VisibleRows];
            AccessibilitySelectedRows = [.. context.SelectedRows];
            AccessibilityColumnHeaderUIElements = [.. context.ColumnHeaders];
            AccessibilityRowHeaderUIElements = [.. context.RowHeaders];
        }

        if (!context.SelectedChildren.IsEmpty || IsCollectionContainer(node.Role))
            AccessibilitySelectedChildren = [.. context.SelectedChildren];

        AccessibilityChildren = [.. context.Children];
        AccessibilityChildrenInNavigationOrder = [.. context.NavigationChildren];
        AccessibilityCustomActions = AccessibilityEnabled
            ? [.. node.Actions.Choose(act => Custom(act).Map(name => new NSAccessibilityCustomAction(name, () => Sent(act))))]
            : [];
        _allowedSelectors = AllowedSelectors();
        return unit;
    }

    private FrozenSet<string> AllowedSelectors() {
        Seq<string> allowed = Seq(
                (Allow: Offers(Act.Press), Name: "accessibilityPerformPress"),
                (Allow: Offers(Act.Increment), Name: "accessibilityPerformIncrement"),
                (Allow: Offers(Act.Decrement), Name: "accessibilityPerformDecrement"),
                (Allow: Offers(Act.ShowMenu), Name: "accessibilityPerformShowMenu"),
                (Allow: Offers(Act.Cancel), Name: "accessibilityPerformCancel"),
                (Allow: Offers(Act.Confirm), Name: "accessibilityPerformConfirm"),
                (Allow: Selectable && Offers(Act.Press), Name: "accessibilityPerformPick"),
                (Allow: Offers(Act.Delete), Name: "accessibilityPerformDelete"),
                (Allow: _rangeWritable || _textWritable, Name: "setAccessibilityValue:"),
                (Allow: _focusable, Name: "setAccessibilityFocused:"),
                (Allow: _hasText && AccessibilityEnabled && !_secret, Name: "setAccessibilitySelectedTextRange:"))
            .Filter(static row => row.Allow)
            .Map(static row => row.Name)
            .Strict();
        return FrozenSet.ToFrozenSet(allowed, StringComparer.Ordinal);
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

    private static Option<string> HelpOf(AccessibilityNode node) {
        Seq<string> parts = toSeq(Seq(
                node.Spoken.Help,
                node.Spoken.Validation.Filter(static validation => validation.Invalid).Bind(static validation => validation.Message),
                node.Spoken.StatusText)
            .Somes()
            .Filter(static part => !string.IsNullOrWhiteSpace(part))
            .AsEnumerable()
            .Distinct(StringComparer.Ordinal))
            .Strict();
        return parts.IsEmpty ? None : Some(string.Join(' ', parts));
    }

    private static bool IsCollectionContainer(AccessRole role)
        => role == AccessRole.List || role == AccessRole.TabList || role == AccessRole.RadioGroup
            || role == AccessRole.Tree || role == AccessRole.Grid || role == AccessRole.Menu;

    // --- [HIT_TESTING]

    internal Option<NSObject> HitTest(SKPoint panePoint, CGPoint screenPoint) {
        if (_visibleFrame.ForAll(clip => !clip.Contains(panePoint))) return None;
        return _children.Rev().Choose(child => child switch {
            AppKitAccessibility element => element.HitTest(panePoint, screenPoint),
            NSView native => HitNative(native, panePoint, screenPoint),
            _ => None,
        }).Head || Some<NSObject>(this);
    }

    private Option<NSObject> HitNative(NSView native, SKPoint panePoint, CGPoint screenPoint) {
        if (_pane is null || native.IsHiddenOrHasHiddenAncestor) return None;
        CGPoint inNative = native.ConvertPointFromView(new CGPoint(panePoint.X, panePoint.Y), _pane);
        return native.Bounds.Contains(inNative)
            ? Optional(native.GetAccessibilityHitTest(screenPoint)) || Some<NSObject>(native)
            : None;
    }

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
        set {
            if (!_hasText || _secret || !AccessibilityEnabled) return;
            int length = _textContent.Map(static text => text.Length).IfNone(0);
            int start = int.Clamp((int)value.Location, 0, length);
            int end = int.Clamp((int)(value.Location + value.Length), start, length);
            _selectedTextRange = new NSRange(start, end - start);
            base.AccessibilitySelectedTextRange = _selectedTextRange;
        }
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

    public override NSRange GetAccessibilityRangeForLine(nint line) {
        if (_secret || _textContent.IsNone) return new NSRange(0, 0);
        string text = _textContent.IfNone("");
        if (_activeSession.Bind(static session => session.Geometry).IsSome) {
            return _activeSession.Bind(static session => session.Geometry).Map(geo => {
                int target = (int)nint.Max(0, line);
                int offset = 0;
                for (int currentLine = 0; currentLine <= target && offset <= text.Length; currentLine++) {
                    (int start, int end) = geo.LineRange(offset);
                    if (currentLine == target) return new NSRange(start, int.Max(0, end - start));
                    if (end >= text.Length) return new NSRange(start, int.Max(0, end - start));
                    offset = end < text.Length && text[end] is '\n' ? end + 1 : int.Max(offset + 1, end);
                }

                return new NSRange(text.Length, 0);
            }).IfNone(new NSRange(0, text.Length));
        }

        return new NSRange(0, text.Length);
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
        int start = int.Clamp((int)nint.Max(0, range.Location), 0, length);
        int end = int.Clamp((int)nint.Max(start, range.Location + nint.Max(0, range.Length)), start, length);
        return (start, end);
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
                ((details & AccessChangeKind.Label) is not AccessChangeKind.None, NSView.TitleChangedNotification),
                ((details & (AccessChangeKind.Value | AccessChangeKind.Range | AccessChangeKind.Text | AccessChangeKind.Validation | AccessChangeKind.Live)) is not AccessChangeKind.None,
                    NSView.ValueChangedNotification),
                ((details & AccessChangeKind.Selection) is not AccessChangeKind.None, SelectionNotification(node)),
                ((details & AccessChangeKind.Expanded) is not AccessChangeKind.None,
                    node.Bind(static held => held.Spoken.Expanded).IfNone(noneValue: false) ? NSView.RowExpandedNotification : NSView.RowCollapsedNotification),
                ((details & AccessChangeKind.Grid) is not AccessChangeKind.None, NSView.RowCountChangedNotification),
                ((details & (AccessChangeKind.Structure | AccessChangeKind.Geometry | AccessChangeKind.Role)) is not AccessChangeKind.None, NSView.LayoutChangedNotification))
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
        => s_guardedSelectors.Contains(selector.Name)
            ? _allowedSelectors.Contains(selector.Name)
            : base.IsAccessibilitySelectorAllowed(selector);

    private bool Selectable => _role == AccessRole.Radio || _role == AccessRole.Tab || _role == AccessRole.ListItem
        || _role == AccessRole.TreeItem || _role == AccessRole.GridCell || _role == AccessRole.MenuItem;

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
