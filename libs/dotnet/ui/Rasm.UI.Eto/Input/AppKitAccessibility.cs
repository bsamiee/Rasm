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
[Register("RasmAppKitAccessibility")]
internal sealed class AppKitAccessibility : NSAccessibilityElement {

    // --- [STATE]

    private static readonly HashMap<AccessRole, (NSString Role, Option<NSString> Subrole)> s_roles = HashMap<AccessRole, (NSString Role, Option<NSString> Subrole)>(
        (AccessRole.Text, (NSAccessibilityRoles.StaticTextRole, None)), (AccessRole.Image, (NSAccessibilityRoles.ImageRole, None)), (AccessRole.Heading, (NSAccessibilityRoles.HeadingRole, None)),
        (AccessRole.Link, (NSAccessibilityRoles.LinkRole, None)), (AccessRole.Button, (NSAccessibilityRoles.ButtonRole, None)), (AccessRole.MenuButton, (NSAccessibilityRoles.MenuButtonRole, None)),
        (AccessRole.PopUpButton, (NSAccessibilityRoles.PopUpButtonRole, None)), (AccessRole.Disclosure, (NSAccessibilityRoles.DisclosureTriangleRole, None)),
        (AccessRole.CheckBox, (NSAccessibilityRoles.CheckBoxRole, None)), (AccessRole.Switch, (NSAccessibilityRoles.CheckBoxRole, NSAccessibilitySubroles.SwitchSubrole)),
        (AccessRole.Radio, (NSAccessibilityRoles.RadioButtonRole, None)), (AccessRole.Tab, (NSAccessibilityRoles.RadioButtonRole, NSAccessibilitySubroles.TabButtonSubrole)),
        (AccessRole.ListItem, (NSAccessibilityRoles.GroupRole, None)), (AccessRole.TreeItem, (NSAccessibilityRoles.RowRole, NSAccessibilitySubroles.OutlineRowSubrole)),
        (AccessRole.GridCell, (NSAccessibilityRoles.CellRole, None)), (AccessRole.MenuItem, (NSAccessibilityRoles.MenuItemRole, None)), (AccessRole.Slider, (NSAccessibilityRoles.SliderRole, None)),
        (AccessRole.Handle, (NSAccessibilityRoles.HandleRole, None)), (AccessRole.Separator, (NSAccessibilityRoles.SplitterRole, None)), (AccessRole.TextBox, (NSAccessibilityRoles.TextFieldRole, None)),
        (AccessRole.ProgressBar, (NSAccessibilityRoles.ProgressIndicatorRole, None)), (AccessRole.Group, (NSAccessibilityRoles.GroupRole, None)),
        (AccessRole.ScrollArea, (NSAccessibilityRoles.ScrollAreaRole, None)), (AccessRole.Status, (NSAccessibilityRoles.StaticTextRole, None)),
        (AccessRole.Dialog, (NSAccessibilityRoles.GroupRole, NSAccessibilitySubroles.DialogSubrole)), (AccessRole.Popover, (NSAccessibilityRoles.PopoverRole, None)),
        (AccessRole.Tooltip, (NSAccessibilityRoles.HelpTagRole, None)), (AccessRole.Toolbar, (NSAccessibilityRoles.ToolbarRole, None)), (AccessRole.RadioGroup, (NSAccessibilityRoles.RadioGroupRole, None)),
        (AccessRole.TabList, (NSAccessibilityRoles.TabGroupRole, None)), (AccessRole.List, (NSAccessibilityRoles.ListRole, None)), (AccessRole.Tree, (NSAccessibilityRoles.OutlineRole, None)),
        (AccessRole.Row, (NSAccessibilityRoles.RowRole, None)), (AccessRole.Grid, (NSAccessibilityRoles.TableRole, None)), (AccessRole.Menu, (NSAccessibilityRoles.MenuRole, None)));

    private readonly Func<Act, bool> _performed;

    internal AppKitAccessibility(Func<Act, bool> performed) => _performed = performed;

    internal AppKitAccessibility(NativeHandle handle) : base(handle) => _performed = static _ => false;

    // --- [SPEECH]

    internal Unit Voiced(AccessibilityNode node, NSObject parent, SKPoint origin, Seq<NSObject> children, bool secret, QuantityFormat format) {
        (AccessibilityParent, AccessibilityFrameInParentSpace) = (parent, new CGRect(node.Frame.Left - origin.X, node.Frame.Top - origin.Y, node.Frame.Width, node.Frame.Height));
        Option<AccessValue> value = node.Spoken.Value.Filter(_ => !secret);
        Option<AccessValue.Ranged> ranged = value.Bind(static held => held switch {
            AccessValue.Ranged spanned => Some(spanned),
            AccessValue.Text or AccessValue.Point => None,
        });
        AccessibilityRole = s_roles.Find(node.Role).Map(static held => held.Role.ToString()).IfNone(static () => NSAccessibilityRoles.UnknownRole.ToString());
        AccessibilitySubrole = s_roles.Find(node.Role).Bind(static held => held.Subrole).Map(static subrole => subrole.ToString()).ValueUnsafe();
        (AccessibilityLabel, AccessibilityHelp) = (node.Spoken.Label.ValueUnsafe(), node.Spoken.Help.ValueUnsafe());
        (AccessibilityEnabled, AccessibilityFocused, AccessibilitySelected) = (!node.Phase.Has(StyleState.Disabled), node.Phase.Has(StyleState.Focused), node.Phase.Has(StyleState.Chosen));
        AccessibilityValue = value.Map(NSObject (held) => held switch {
            AccessValue.Ranged spanned => NSNumber.FromDouble(spanned.Value),
            AccessValue.Text or AccessValue.Point => new NSString(held.Spoken(format)),
        }).ValueUnsafe();
        AccessibilityValueDescription = value.Map(held => held.Spoken(format)).ValueUnsafe();
        AccessibilityMinValue = ranged.Map(static NSObject (held) => NSNumber.FromDouble(held.Min)).ValueUnsafe();
        AccessibilityMaxValue = ranged.Map(static NSObject (held) => NSNumber.FromDouble(held.Max)).ValueUnsafe();
        node.Spoken.Expanded.Iter(expanded => AccessibilityExpanded = expanded);
        node.Spoken.Orientation.Iter(along => AccessibilityOrientation = along.Map(horizontal: NSAccessibilityOrientation.Horizontal, vertical: NSAccessibilityOrientation.Vertical));
        AccessibilityChildren = [.. children];
        AccessibilityCustomActions = [.. node.Actions.Choose(act => Custom(act).Map(name => new NSAccessibilityCustomAction(name, () => _performed(act))))];
        return unit;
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
            AccessibilityNotice.Changed changed => element(changed.Element).Iter(held => ignore(Told(held, changed.Change.Map(value: NSView.ValueChangedNotification, selection: NSView.SelectedChildrenChangedNotification), told: null))),
            AccessibilityNotice.FocusChanged focus => element(focus.Element).Iter(static held => ignore(Told(held, NSView.UIElementFocusedChangedNotification, told: null))),
            AccessibilityNotice.LayoutChanged => Told(pane, NSView.LayoutChangedNotification, told: null),
            AccessibilityNotice.Detent => Ticked(),
        };

    private static Unit Announced(AccessibilityNotice.Announced announced, NSView pane) {
        using NSString text = new(announced.Text);
        return Told(
            Optional<NSObject>(pane.Window).IfNone(pane),
            NSView.AnnouncementRequestedNotification,
            NSDictionary.FromObjectsAndKeys(
                [text, NSNumber.FromInt64((long)(announced.Interrupts ? NSAccessibilityPriorityLevel.High : NSAccessibilityPriorityLevel.Medium))],
                [NSAccessibilityNotificationUserInfoKeys.AnnouncementKey, NSAccessibilityNotificationUserInfoKeys.PriorityKey]));
    }

    private static Unit Told(NSObject element, NSString name, NSDictionary? told) {
        NSAccessibility.PostNotification(element, name, told);
        return unit;
    }

    private static Unit Ticked() {
        NSHapticFeedbackManager.DefaultPerformer.PerformFeedback(NSHapticFeedbackPattern.Alignment, NSHapticFeedbackPerformanceTime.Now);
        return unit;
    }

    // --- [ACTIONS]

    public override bool AccessibilityPerformPress() => _performed(Act.Press);

    public override bool AccessibilityPerformIncrement() => _performed(Act.Increment);

    public override bool AccessibilityPerformDecrement() => _performed(Act.Decrement);

    public override bool AccessibilityPerformShowMenu() => _performed(Act.ShowMenu);

    public override bool AccessibilityPerformCancel() => _performed(Act.Cancel);

    public override bool AccessibilityPerformConfirm() => _performed(Act.Confirm);

    public override bool AccessibilityPerformPick() => _performed(Act.Press);

    public override bool AccessibilityPerformDelete() => _performed(Act.Delete);
}
