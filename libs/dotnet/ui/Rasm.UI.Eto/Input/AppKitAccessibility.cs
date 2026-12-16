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

    private readonly Func<Act, bool> _performed;

    internal AppKitAccessibility(Func<Act, bool> performed) => _performed = performed;

    internal AppKitAccessibility(NativeHandle handle) : base(handle) => _performed = static _ => false;

    // --- [SPEECH]

    internal Unit Voiced(AccessibilityNode node, NSObject parent, SKPoint origin, Seq<NSObject> children, Option<TextSession> entering, QuantityFormat format) {
        (AccessibilityParent, AccessibilityFrameInParentSpace) = (parent, new CGRect(node.Frame.Left - origin.X, node.Frame.Top - origin.Y, node.Frame.Width, node.Frame.Height));
        Option<AccessValue> value = node.Value(entering);
        Option<AccessValue.Ranged> ranged = value.Bind(static held => held.Range);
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
        AccessibilitySubrole = subrole.Match<string?>(Some: static held => held.ToString(), None: static () => null);
        AccessibilityLabel = node.Spoken.Label.Match<string?>(Some: static label => label, None: static () => null);
        AccessibilityHelp = node.Spoken.Help.Match<string?>(Some: static help => help, None: static () => null);
        AccessibilityEnabled = !node.Phase.Has(StyleState.Disabled);
        AccessibilityFocused = node.Phase.Has(StyleState.Focused);
        AccessibilitySelected = node.Phase.Has(StyleState.Chosen);
        string? description = value.Match<string?>(Some: held => held.Spoken(format), None: static () => null);
        AccessibilityValueDescription = description;
        AccessibilityValue = ranged.Match<NSObject?>(
            Some: static held => NSNumber.FromDouble(held.Value),
            None: () => description is { } spoken ? new NSString(spoken) : null);
        AccessibilityMinValue = ranged.Match<NSObject?>(Some: static held => NSNumber.FromDouble(held.Min), None: static () => null);
        AccessibilityMaxValue = ranged.Match<NSObject?>(Some: static held => NSNumber.FromDouble(held.Max), None: static () => null);
        AccessibilityExpanded = node.Spoken.Expanded.IfNone(false);
        AccessibilityOrientation = node.Spoken.Orientation.Map(static along => along.Map(horizontal: NSAccessibilityOrientation.Horizontal, vertical: NSAccessibilityOrientation.Vertical))
            .IfNone(NSAccessibilityOrientation.Unknown);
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
            AccessibilityNotice.Changed changed => element(changed.Element).Iter(held => NSAccessibility.PostNotification(held,
                changed.Change.Map(value: NSView.ValueChangedNotification, selection: NSView.SelectedChildrenChangedNotification), null)),
            AccessibilityNotice.FocusChanged focus => element(focus.Element).Iter(static held => NSAccessibility.PostNotification(held, NSView.UIElementFocusedChangedNotification, null)),
            AccessibilityNotice.LayoutChanged => fun(() => NSAccessibility.PostNotification(pane, NSView.LayoutChangedNotification, null))(),
            AccessibilityNotice.Detent(_, var kind) => Optional(NSHapticFeedbackManager.DefaultPerformer).Iter(performer =>
                performer.PerformFeedback(kind.Map(alignment: NSHapticFeedbackPattern.Alignment, limit: NSHapticFeedbackPattern.LevelChange), NSHapticFeedbackPerformanceTime.Now)),
        };

    private static Unit Announced(AccessibilityNotice.Announced announced, NSView pane) {
        using NSString text = new(announced.Text);
        using NSNumber priority = NSNumber.FromInt64((long)(announced.Live.Interrupts ? NSAccessibilityPriorityLevel.High : NSAccessibilityPriorityLevel.Medium));
        using NSDictionary details = NSDictionary.FromObjectsAndKeys([text, priority], [NSAccessibilityNotificationUserInfoKeys.AnnouncementKey, NSAccessibilityNotificationUserInfoKeys.PriorityKey]);
        NSAccessibility.PostNotification(Optional<NSObject>(pane.Window).IfNone(pane), NSView.AnnouncementRequestedNotification, details);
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
