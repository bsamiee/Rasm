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

namespace Rasm.UI.Eto.Input;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal sealed class AppKitAccessibility : NSAccessibilityElement {

    // --- [STATE]

    private readonly NSView? _pane;
    private readonly Option<Key> _key;
    private readonly Func<InputEvent, bool> _sent;
    private Seq<Act> _actions;
    private AccessRole _role = AccessRole.Group;
    private CGRect _frame;
    private bool _writable;

    internal AppKitAccessibility(NSView pane, Key key, Func<InputEvent, bool> sent) => (_pane, _key, _sent) = (pane, Some(key), sent);

    internal AppKitAccessibility(NativeHandle handle) : base(handle) => _sent = static _ => false;

    // --- [SPEECH]

    internal Unit Voiced(AccessibilityNode node, NSObject parent, Seq<NSObject> children, Option<NSObject> title, Seq<NSObject> titles,
        Option<TextSession> entering, QuantityFormat format) {
        (AccessibilityParent, _frame, _actions, _role) =
            (parent, new CGRect(node.Frame.Left, node.Frame.Top, node.Frame.Width, node.Frame.Height), node.Actions, node.Role);
        Option<AccessValue> value = node.Value(entering);
        Option<AccessValue.Ranged> ranged = value.Bind(static held => held is AccessValue.Ranged range ? Some(range) : None);
        (NSString role, Option<NSString> subrole) = node.Role.Map<(NSString Role, Option<NSString> Subrole)>(
            text: (NSAccessibilityRoles.StaticTextRole, None), image: (NSAccessibilityRoles.ImageRole, None), heading: (NSAccessibilityRoles.HeadingRole, None),
            link: (NSAccessibilityRoles.LinkRole, None), button: (NSAccessibilityRoles.ButtonRole, None), menuButton: (NSAccessibilityRoles.MenuButtonRole, None),
            popUpButton: (NSAccessibilityRoles.PopUpButtonRole, None), disclosure: (NSAccessibilityRoles.DisclosureTriangleRole, None),
            checkBox: (NSAccessibilityRoles.CheckBoxRole, None), @switch: (NSAccessibilityRoles.CheckBoxRole, NSAccessibilitySubroles.SwitchSubrole),
            radio: (NSAccessibilityRoles.RadioButtonRole, None), tab: (NSAccessibilityRoles.RadioButtonRole, NSAccessibilitySubroles.TabButtonSubrole),
            listItem: (NSAccessibilityRoles.GroupRole, None), treeItem: (NSAccessibilityRoles.RowRole, NSAccessibilitySubroles.OutlineRowSubrole),
            gridCell: (NSAccessibilityRoles.CellRole, None), menuItem: (NSAccessibilityRoles.MenuItemRole, None), slider: (NSAccessibilityRoles.SliderRole, None),
            handle: (NSAccessibilityRoles.HandleRole, None), separator: (NSAccessibilityRoles.SplitterRole, None), textBox: (NSAccessibilityRoles.TextFieldRole, None),
            progressBar: (NSAccessibilityRoles.ProgressIndicatorRole, None), group: (NSAccessibilityRoles.GroupRole, None),
            scrollArea: (NSAccessibilityRoles.ScrollAreaRole, None), status: (NSAccessibilityRoles.StaticTextRole, None),
            dialog: (NSAccessibilityRoles.GroupRole, NSAccessibilitySubroles.DialogSubrole), popover: (NSAccessibilityRoles.PopoverRole, None),
            tooltip: (NSAccessibilityRoles.HelpTagRole, None), toolbar: (NSAccessibilityRoles.ToolbarRole, None), radioGroup: (NSAccessibilityRoles.RadioGroupRole, None),
            tabList: (NSAccessibilityRoles.TabGroupRole, None), list: (NSAccessibilityRoles.ListRole, None), tree: (NSAccessibilityRoles.OutlineRole, None),
            row: (NSAccessibilityRoles.RowRole, None), grid: (NSAccessibilityRoles.TableRole, None), menu: (NSAccessibilityRoles.MenuRole, None));
        AccessibilityRole = role.ToString();
        AccessibilitySubrole = subrole.Map(static held => held.ToString()).ValueUnsafe();
        AccessibilityLabel = node.Spoken.Label.ValueUnsafe();
        AccessibilityTitleUIElement = title.ValueUnsafe();
        AccessibilityServesAsTitleForUIElements = [.. titles];
        AccessibilityHelp = node.Spoken.Help.ValueUnsafe();
        AccessibilityEnabled = !node.Phase.Has(StyleState.Disabled);
        base.AccessibilityFocused = node.Phase.Has(StyleState.Focused);
        _writable = AccessibilityEnabled && ranged.Exists(static range => range.Settable);
        bool selected = node.Phase.Has(StyleState.Chosen);
        AccessibilitySelected = selected;
        AccessibilityModal = node.Role == AccessRole.Dialog;
        Option<string> description = value.Map(held => held.Spoken(format));
        AccessibilityValueDescription = description.ValueUnsafe();
        base.AccessibilityValue = (node.Role == AccessRole.CheckBox || node.Role == AccessRole.Switch || node.Role == AccessRole.Radio || node.Role == AccessRole.Tab)
            ? node.Phase.Has(StyleState.Mixed) ? NSNumber.FromInt32(2) : NSNumber.FromBoolean(selected)
            : (ranged.Map<NSObject>(static held => NSNumber.FromDouble(held.Value))
                || (description || node.Spoken.Label.Filter(_ => node.Role == AccessRole.Text)).Map<NSObject>(static spoken => new NSString(spoken))).ValueUnsafe();
        AccessibilityMinValue = ranged.Map<NSObject>(static held => NSNumber.FromDouble(held.Min)).ValueUnsafe();
        AccessibilityMaxValue = ranged.Map<NSObject>(static held => NSNumber.FromDouble(held.Max)).ValueUnsafe();
        AccessibilityExpanded = node.Spoken.Expanded.IfNone(noneValue: false);
        AccessibilityOrientation = node.Spoken.Orientation
            .Map(static along => along.Map(horizontal: NSAccessibilityOrientation.Horizontal, vertical: NSAccessibilityOrientation.Vertical))
            .IfNone(NSAccessibilityOrientation.Unknown);
        AccessibilityChildren = [.. children];
        AccessibilityCustomActions = AccessibilityEnabled
            ? [.. node.Actions.Choose(act => Custom(act).Map(name => new NSAccessibilityCustomAction(name, () => Sent(act))))]
            : [];
        return unit;
    }

    public override CGRect AccessibilityFrame => _pane is { Window: not null } pane ? NSAccessibility.GetFrameInView(pane, _frame) : CGRect.Empty;

    public override NSObject? AccessibilityValue {
        get => base.AccessibilityValue;
        set => ignore(_writable && value is NSNumber number && _key.Exists(key => _sent(new InputEvent.Assign(key, number.DoubleValue))));
    }

    public override bool AccessibilityFocused {
        get => base.AccessibilityFocused;
        set => ignore(value && Focusable && _key.Exists(key => _sent(new InputEvent.FocusRequested(key))));
    }

    private static Option<string> Custom(Act act)
        => act.Map<Option<string>>(
            press: None, confirm: None, cancel: None, showMenu: None, scrollToVisible: nameof(Act.ScrollToVisible), increment: None, decrement: None,
            reset: nameof(Act.Reset), delete: None, copy: nameof(Act.Copy), cut: nameof(Act.Cut), paste: nameof(Act.Paste), next: nameof(Act.Next), previous: nameof(Act.Previous),
            selectAll: nameof(Act.SelectAll), left: nameof(Act.Left), right: nameof(Act.Right), up: nameof(Act.Up), down: nameof(Act.Down), pageUp: nameof(Act.PageUp),
            pageDown: nameof(Act.PageDown), home: nameof(Act.Home), end: nameof(Act.End), top: nameof(Act.Top), bottom: nameof(Act.Bottom));

    internal static Unit Posted(AccessibilityNotice notice, NSView pane, Func<Key, Option<NSObject>> element)
        => notice switch {
            AccessibilityNotice.Announced announced => Announced(announced, pane),
            AccessibilityNotice.Changed changed => Notified(
                element(changed.Element),
                changed.Change.Map(value: NSView.ValueChangedNotification, selection: NSView.SelectedChildrenChangedNotification)),
            AccessibilityNotice.FocusChanged focus => Notified(element(focus.Element), NSView.UIElementFocusedChangedNotification),
            AccessibilityNotice.LayoutChanged => Notified(pane, NSView.LayoutChangedNotification),
            AccessibilityNotice.Detent(_, var kind) => Optional(NSHapticFeedbackManager.DefaultPerformer).Iter(performer =>
                performer.PerformFeedback(kind.Map(alignment: NSHapticFeedbackPattern.Alignment, limit: NSHapticFeedbackPattern.LevelChange), NSHapticFeedbackPerformanceTime.Now)),
        };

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
            "accessibilityPerformPress" => Offers(Act.Press),
            "accessibilityPerformIncrement" => Offers(Act.Increment),
            "accessibilityPerformDecrement" => Offers(Act.Decrement),
            "accessibilityPerformShowMenu" => Offers(Act.ShowMenu),
            "accessibilityPerformCancel" => Offers(Act.Cancel),
            "accessibilityPerformConfirm" => Offers(Act.Confirm),
            "accessibilityPerformPick" => Selectable && Offers(Act.Press),
            "accessibilityPerformDelete" => Offers(Act.Delete),
            "setAccessibilityValue:" => _writable,
            "setAccessibilityFocused:" => Focusable,
            _ => base.IsAccessibilitySelectorAllowed(selector),
        };

    private bool Selectable => _role == AccessRole.Radio || _role == AccessRole.Tab || _role == AccessRole.ListItem
        || _role == AccessRole.TreeItem || _role == AccessRole.GridCell || _role == AccessRole.MenuItem;

    private bool Offers(Act act) => AccessibilityEnabled && _actions.Exists(action => action == act);

    private bool Focusable => AccessibilityEnabled && !_actions.IsEmpty;

    private bool Sent(Act act) => Offers(act) && _key.Exists(key => _sent(new InputEvent.Perform(act, new Target.Element(key))));

    public override bool AccessibilityPerformPress() => Sent(Act.Press);

    public override bool AccessibilityPerformIncrement() => Sent(Act.Increment);

    public override bool AccessibilityPerformDecrement() => Sent(Act.Decrement);

    public override bool AccessibilityPerformShowMenu() => Sent(Act.ShowMenu);

    public override bool AccessibilityPerformCancel() => Sent(Act.Cancel);

    public override bool AccessibilityPerformConfirm() => Sent(Act.Confirm);

    public override bool AccessibilityPerformPick() => Selectable && Sent(Act.Press);

    public override bool AccessibilityPerformDelete() => Sent(Act.Delete);
}
