using Rasm.Analyzers.Tests.Verifiers;
using Xunit;

namespace Rasm.Analyzers.Tests.Members;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class DefectivePackageMemberTests : CSharpAnalyzerVerifier<PlatformMemberAnalyzer> {
    [Fact]
    public Task ReportsCallsAndMethodGroupsOfDefectivePackageMembersWithFactsAndRemediesAndIgnoresWorkingFormsAndNameof() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Drawing;
        using AppKit;
        using Foundation;
        using Rhino.Display;

        internal static class Defective {
            internal static void Updated(DisplayBitmap shown, Bitmap bitmap) => {|#0:shown.Update(bitmap)|};
            internal static Action<Bitmap> Refreshing(DisplayBitmap shown) => {|#1:shown.Update|};
            internal static DisplayBitmap Created(Bitmap bitmap) => new(bitmap);
            internal static NSObject Observed(EventHandler<NSNotificationEventArgs> handler) => {|#2:NSWorkspace.Notifications.ObserveDisplayOptionsDidChange(handler)|};
            internal static NSObject Scoped(NSObject sender, EventHandler<NSNotificationEventArgs> handler) => {|#3:NSWorkspace.Notifications.ObserveDisplayOptionsDidChange(sender, handler)|};
            internal static string Named => nameof(DisplayBitmap.Update);
        }
        """,
        Diagnostic("RASM3113").WithLocation(0).WithArguments("shown.Update(bitmap)", "flips images vertically while its constructor does not", "create `new DisplayBitmap(bitmap)` per change and dispose the old one"),
        Diagnostic("RASM3113").WithLocation(1).WithArguments("shown.Update", "flips images vertically while its constructor does not", "create `new DisplayBitmap(bitmap)` per change and dispose the old one"),
        Diagnostic("RASM3113").WithLocation(2).WithArguments("NSWorkspace.Notifications.ObserveDisplayOptionsDidChange(handler)", "registers on `NSNotificationCenter.DefaultCenter` while AppKit posts to the workspace center", "call `NSWorkspace.SharedWorkspace.NotificationCenter.AddObserver(NSWorkspace.DisplayOptionsDidChangeNotification, handler)`"),
        Diagnostic("RASM3113").WithLocation(3).WithArguments("NSWorkspace.Notifications.ObserveDisplayOptionsDidChange(sender, handler)", "registers on `NSNotificationCenter.DefaultCenter` while AppKit posts to the workspace center", "call `NSWorkspace.SharedWorkspace.NotificationCenter.AddObserver(NSWorkspace.DisplayOptionsDidChangeNotification, handler)`"));
}
