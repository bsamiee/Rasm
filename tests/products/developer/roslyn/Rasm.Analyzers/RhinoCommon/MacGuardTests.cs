using Microsoft.CodeAnalysis.Testing;
using Rasm.Analyzers.Tests.Verifiers;
using Xunit;

namespace Rasm.Analyzers.Tests.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MacGuardTests : CSharpCodeFixVerifier<MacGuardAnalyzer, EmptyCodeFixProvider> {
    [Fact]
    public Task ReportsMacBreakingMembersThatRunOnMacOS() => VerifyAnalyzerAsync(
        """
        using System;
        using Rhino.Display;
        using Rhino.DocObjects.Tables;

        internal static class Unguarded {
            internal static bool Restored(NamedViewTable table, int index, RhinoViewport viewport) => {|RASM2008:table.RestoreWithAspectRatio(index, viewport)|};

            internal static string[] OnMac() => OperatingSystem.IsMacOS() ? {|RASM2008:Environment.GetCommandLineArgs()|} : [];

            internal static Func<string[]> Deferred() => {|RASM2008:Environment.GetCommandLineArgs|};

            internal static void Docked(RhinoView view) {
                if (!OperatingSystem.IsWindows()) return;
                try {
                    view.Floating = false;
                } finally {
                    view.Redraw();
                }
            }

            internal static void Handled(RhinoView view) {
                try {
                    view.Redraw();
                } catch (InvalidOperationException) {
                    {|RASM2008:view.Floating = false|};
                }
            }

            internal static void Either(RhinoView view, bool windows) {
                if (windows || OperatingSystem.IsWindows()) {|RASM2008:view.Floating = false|};
            }
        }
        """);

    [Fact]
    public Task IgnoresMembersAPlatformTestOrAttributeKeepsOffMacOS() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Runtime.Versioning;
        using Rhino.Display;
        using Rhino.DocObjects.Tables;
        using Rhino.Runtime;

        internal static class Guarded {
            internal static bool Restored(NamedViewTable table, int index, RhinoViewport viewport) => !OperatingSystem.IsMacOS() && table.RestoreWithAspectRatio(index, viewport);

            internal static string[] Returned() {
                if (OperatingSystem.IsMacOS()) return [];
                return Environment.GetCommandLineArgs();
            }

            internal static string[] Held() {
                bool mac = OperatingSystem.IsMacOS();
                return mac ? [] : Environment.GetCommandLineArgs();
            }

            internal static string[] Negated() {
                bool other = !OperatingSystem.IsMacOS();
                return other ? Environment.GetCommandLineArgs() : [];
            }

            internal static Action? Deferred(RhinoView view) => HostUtils.RunningOnWindows ? () => view.Floating = false : null;

            internal static void Floated(RhinoView view, bool floating) {
                view.Floating = true;
                view.Floating = floating;
            }

            [SupportedOSPlatform("windows")]
            internal static string[] Windows() => Environment.GetCommandLineArgs();
        }
        """);
}
