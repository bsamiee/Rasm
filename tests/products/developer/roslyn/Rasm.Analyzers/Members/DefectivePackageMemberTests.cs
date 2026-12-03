using Microsoft.CodeAnalysis.Testing;
using Rasm.Analyzers.Tests.Verifiers;
using Xunit;

namespace Rasm.Analyzers.Tests.Members;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class DefectivePackageMemberTests : CSharpCodeFixVerifier<PlatformMemberAnalyzer, EmptyCodeFixProvider> {
    [Fact]
    public Task ReportsCallsAndMethodGroupsOfDefectivePackageMembersAndIgnoresTheirWorkingFormAndNameof() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Drawing;
        using AppKit;
        using Foundation;
        using Rhino.Display;

        internal static class Defective {
            internal static Action<Bitmap> Refreshing(DisplayBitmap shown) => {|RASM3113:shown.Update|};
            internal static DisplayBitmap Created(Bitmap bitmap) => new(bitmap);
            internal static NSObject Observed(EventHandler<NSNotificationEventArgs> handler) => {|RASM3113:NSWorkspace.Notifications.ObserveDisplayOptionsDidChange(handler)|};
            internal static NSObject Scoped(NSObject sender, EventHandler<NSNotificationEventArgs> handler) => {|RASM3113:NSWorkspace.Notifications.ObserveDisplayOptionsDidChange(sender, handler)|};
            internal static string Named => nameof(DisplayBitmap.Update);
        }
        """);
}
