extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class DisplayModeOverrideTests : CSharpAnalyzerVerifier<DisplayModeOverrideRule> {
    [Fact]
    public Task ReportsAnOverrideResultReturnedAssignedOrReadThroughAConditionalAccess() => VerifyAnalyzerAsync(
        """
        using System;
        using Rhino.Display;
        using Rhino.DocObjects;

        internal static class Overrides {
            internal static bool Returned(ObjectAttributes staged, DisplayModeDescription description) => {|#0:staged.SetDisplayModeOverride(description)|};

            internal static void Assigned(ObjectAttributes staged, DisplayModeDescription description, Guid viewport, out bool done) => done = {|#1:staged.SetDisplayModeOverride(description, viewport)|};

            internal static bool? ReadsIfPresent(ObjectAttributes? staged, DisplayModeDescription description) => staged?{|#2:.SetDisplayModeOverride(description)|};
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("staged.SetDisplayModeOverride(description)"),
        Diagnostic().WithLocation(1).WithArguments("staged.SetDisplayModeOverride(description, viewport)"),
        Diagnostic().WithLocation(2).WithArguments(".SetDisplayModeOverride(description)"));

    [Fact]
    public Task KeepsAnOverrideCalledAsAStatementOrDiscarded() => VerifyAnalyzerAsync(
        """
        using System;
        using Rhino.Display;
        using Rhino.DocObjects;

        internal static class Overrides {
            internal static void Discarded(ObjectAttributes staged, DisplayModeDescription description, Guid viewport) => _ = staged.SetDisplayModeOverride(description, viewport);

            internal static void Stated(ObjectAttributes staged, DisplayModeDescription description) => staged.SetDisplayModeOverride(description);

            internal static void AppliesIfPresent(ObjectAttributes? staged, DisplayModeDescription description) => staged?.SetDisplayModeOverride(description);
        }
        """);
}
