extern alias rhino;

using Microsoft.CodeAnalysis;
using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MacGuardTests : CSharpAnalyzerVerifier<MacGuardRule> {
    private const string RestoreFact = "asserts and aborts Rhino when a docked target's aspect differs from its named view's";
    private const string FloatingFact = "destroys a floated view in place of docking it";
    private const string ArgsFact = "returns only Rhino's .NET startup assembly";
    private const string GuardRemedy = "guard it with `!OperatingSystem.IsMacOS()`";
    private const string ArgsRemedy = "read `NSProcessInfo.ProcessInfo.Arguments`";

    [Fact]
    public Task RejectsImmediateOpenFailureOnMacWhileAllowingDeferredReadinessAndWindows() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Runtime.Versioning;
        using Rhino;

        internal static class Documents {
            internal static RhinoDoc Open(string file)
                => {|#0:RhinoDoc.Open(file, out _)|} ?? throw new InvalidOperationException(file);

            internal static RhinoDoc OpenInteractive(string file)
                => {|#1:RhinoDoc.OpenInteractive(file, out _)|} ?? throw new InvalidOperationException(file);

            internal static void OpenWhenReady(string file, Action<RhinoDoc> useDocument) {
                RhinoDoc.EndOpenDocumentInitialViewUpdate += OnReady;
                _ = RhinoDoc.Open(file, out _);

                void OnReady(object? sender, DocumentEventArgs opened) {
                    if (opened.Document is not { } document || document.Path != file) return;
                    RhinoDoc.EndOpenDocumentInitialViewUpdate -= OnReady;
                    useDocument(document);
                }
            }

            internal static RhinoDoc OpenOnWindows(string file)
                => OperatingSystem.IsWindows() ? (RhinoDoc.Open(file, out _) ?? throw new InvalidOperationException(file)) : throw new PlatformNotSupportedException();

            internal static RhinoDoc OpenDetached(string file)
                => RhinoDoc.OpenHeadless(file) ?? throw new InvalidOperationException(file);

            [UnsupportedOSPlatform("macos99.0")]
            internal static RhinoDoc OpenOnEarlierMac(string file)
                => {|#2:RhinoDoc.Open(file, out _)|} ?? throw new InvalidOperationException(file);
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("RhinoDoc.Open(file, out _)", "can return null before the document window opens", "wait for document readiness before treating null as a failure"),
        Diagnostic().WithLocation(1).WithArguments("RhinoDoc.OpenInteractive(file, out _)", "can return null before the document window opens", "wait for document readiness before treating null as a failure"),
        Diagnostic().WithLocation(2).WithArguments("RhinoDoc.Open(file, out _)", "can return null before the document window opens", "wait for document readiness before treating null as a failure"));

    [Fact]
    public Task ReportsMacBreakingMembersThatReachMacOSIncludingMultiPlatformSupportedIncludingMacOS() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Runtime.Versioning;
        using Rhino.Display;
        using Rhino.DocObjects.Tables;

        internal static class Unguarded {
            internal static bool Restored(NamedViewTable table, int index, RhinoViewport viewport) => {|#0:table.RestoreWithAspectRatio(index, viewport)|};

            internal static string[] OnMac() => OperatingSystem.IsMacOS() ? {|#1:Environment.GetCommandLineArgs()|} : [];

            internal static Func<string[]> Deferred() => {|#2:Environment.GetCommandLineArgs|};

            internal static void Handled(RhinoView view) {
                try {
                    view.Redraw();
                } catch (InvalidOperationException) {
                    {|#3:view.Floating = false|};
                }
            }

            internal static void Either(RhinoView view, bool windows) {
                if (windows || OperatingSystem.IsWindows()) {|#4:view.Floating = false|};
            }

            internal static void BoundDock(RhinoView view) {
                bool floated = false;
                {|#6:view.Floating = floated|};
            }

            [SupportedOSPlatform("windows")]
            [SupportedOSPlatform("macos")]
            internal static string[] BothPlatforms() => {|#5:Environment.GetCommandLineArgs()|};
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("table.RestoreWithAspectRatio(index, viewport)", RestoreFact, GuardRemedy),
        Diagnostic().WithLocation(1).WithArguments("Environment.GetCommandLineArgs()", ArgsFact, ArgsRemedy),
        Diagnostic().WithLocation(2).WithArguments("Environment.GetCommandLineArgs", ArgsFact, ArgsRemedy),
        Diagnostic().WithLocation(3).WithArguments("view.Floating = false", FloatingFact, GuardRemedy),
        Diagnostic().WithLocation(4).WithArguments("view.Floating = false", FloatingFact, GuardRemedy),
        Diagnostic().WithLocation(5).WithArguments("Environment.GetCommandLineArgs()", ArgsFact, ArgsRemedy),
        Diagnostic().WithLocation(6).WithArguments("view.Floating = floated", FloatingFact, GuardRemedy));

    [Fact]
    public Task IgnoresMembersGuardedByPlatformTestsOrMethodAndClassPlatformAttributes() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Runtime.Versioning;
        using Rhino.Display;
        using Rhino.DocObjects.Tables;
        using Rhino.Runtime;

        internal static class Guarded {
            internal static bool Restored(NamedViewTable table, int index, RhinoViewport viewport) => !OperatingSystem.IsMacOS() && table.RestoreWithAspectRatio(index, viewport);

            internal static bool OnNonOsx(NamedViewTable table, int index, RhinoViewport viewport) => !HostUtils.RunningOnOSX && table.RestoreWithAspectRatio(index, viewport);

            internal static string[] OnLinux() => OperatingSystem.IsLinux() ? Environment.GetCommandLineArgs() : [];

            internal static string[] Returned() {
                if (OperatingSystem.IsMacOS()) return [];
                return Environment.GetCommandLineArgs();
            }

            internal static void Docked(RhinoView view) {
                if (!OperatingSystem.IsWindows()) return;
                try {
                    view.Floating = false;
                } finally {
                    view.Redraw();
                }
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

            internal static void Floated(RhinoView view) => view.Floating = true;

            [SupportedOSPlatform("windows")]
            [SupportedOSPlatform("linux")]
            internal static string[] NonMacSupported() => Environment.GetCommandLineArgs();

            [UnsupportedOSPlatform("macos")]
            internal static string[] UnsupportedMac() => Environment.GetCommandLineArgs();

            [UnsupportedOSPlatform("osx")]
            internal static string[] UnsupportedOsx() => Environment.GetCommandLineArgs();
        }

        [UnsupportedOSPlatform("macos")]
        internal static class WindowsOnlyHost {
            internal static void Dock(RhinoView view) => view.Floating = false;
        }
        """);

    [Fact]
    public Task IgnoresMembersInAssemblyExcludedFromMacOS() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Runtime.Versioning;
        using Rhino.Display;

        [assembly: UnsupportedOSPlatform("macos")]

        internal static class WindowsAssembly {
            internal static string[] Args() => Environment.GetCommandLineArgs();
            internal static void Dock(RhinoView view) => view.Floating = false;
        }
        """);

    [Fact]
    public Task ExemptsGetCommandLineArgsInConsoleEntryPointWhileStillReportingRhinoMacBreaks() => VerifyAsync(
        new() {
            OutputKind = OutputKind.ConsoleApplication,
            TestCode = """
                using System;
                using Rhino.Display;

                Console.WriteLine(Environment.GetCommandLineArgs().Length);
                static void Dock(RhinoView view) => {|#0:view.Floating = false|};
                Action<RhinoView> _ = Dock;
                """,
        },
        Diagnostic().WithLocation(0).WithArguments("view.Floating = false", FloatingFact, GuardRemedy));
}
