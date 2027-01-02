using Microsoft.CodeAnalysis;
using Taraz.Rhino.Hosting;
using Xunit;

namespace Taraz.Tests.Rhino.Hosting;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MacGuardTests : RhinoRuleTest<MacGuardRule> {
    [Fact]
    public Task AnImmediateNullDoesNotProveThatAnInteractiveOpenFailed()
        => VerifyAnalyzerAsync("""
        using System;
        using Rhino;

        internal static class Documents {
            internal static RhinoDoc Open(string file) {
                RhinoDoc? opened = {|TRH0103:RhinoDoc.Open(file, out _)|};
                if (opened is null) throw new InvalidOperationException(file);
                return opened;
            }

            internal static RhinoDoc Interactive(string file)
                => {|TRH0103:RhinoDoc.OpenInteractive(file, out _)|} ?? throw new InvalidOperationException(file);

            internal static void WhenReady(string file, Action<RhinoDoc> use) {
                RhinoDoc.EndOpenDocumentInitialViewUpdate += OnReady;
                _ = RhinoDoc.Open(file, out _);

                void OnReady(object? sender, DocumentEventArgs opened) {
                    if (opened.Document is not { } document || document.Path != file) return;
                    RhinoDoc.EndOpenDocumentInitialViewUpdate -= OnReady;
                    use(document);
                }
            }

            internal static RhinoDoc Detached(string file)
                => RhinoDoc.OpenHeadless(file) ?? throw new InvalidOperationException(file);

            internal static RhinoDoc Windows(string file)
                => OperatingSystem.IsWindows() ? RhinoDoc.Open(file, out _) ?? throw new InvalidOperationException(file)
                    : throw new PlatformNotSupportedException();
        }
        """);

    [Fact]
    public Task OnlyDockingRequiresAPlatformExclusionEvenWhenTheValueComesFromALocal()
        => VerifyAnalyzerAsync("""
        using System;
        using Rhino.Display;

        internal static class Views {
            internal static void Toggle(RhinoView view, bool force) {
                if (!view.Floating) view.Floating = true;
                bool docked = false;
                if (force || OperatingSystem.IsWindows()) {|TRH0103:view.Floating = docked|};
                if (!OperatingSystem.IsWindows()) return;
                view.Floating = docked;
            }
        }
        """);

    [Fact]
    public Task APlatformGuardProtectsOnlyTheRestoresItDominates()
        => VerifyAnalyzerAsync("""
        using System;
        using System.Runtime.InteropServices;
        using Rhino.Display;
        using Rhino.DocObjects.Tables;
        using Rhino.Runtime;

        internal static class Views {
            internal static bool Restore(NamedViewTable table, int index, RhinoViewport viewport) {
                if (!OperatingSystem.IsOSPlatform("macos")) return table.RestoreWithAspectRatio(index, viewport);
                return {|TRH0103:table.RestoreWithAspectRatio(index, viewport)|};
            }

            internal static bool FromRuntime(NamedViewTable table, int index, RhinoViewport viewport)
                => !RuntimeInformation.IsOSPlatform(OSPlatform.OSX) && table.RestoreWithAspectRatio(index, viewport);

            internal static bool FromHost(NamedViewTable table, int index, RhinoViewport viewport)
                => !HostUtils.RunningOnOSX && table.RestoreWithAspectRatio(index, viewport);
        }
        """);

    [Fact]
    public Task RestrictingSomeMacVersionsStillExposesPluginStartupArguments()
        => VerifyAnalyzerAsync("""
        using System;
        using System.Runtime.Versioning;
        using Rhino.PlugIns;

        internal sealed class Extension : PlugIn;

        internal static class Arguments {
            [UnsupportedOSPlatform("macos99.0")]
            internal static Func<string[]> Deferred() => {|TRH0103:Environment.GetCommandLineArgs|};

            [SupportedOSPlatform("windows")]
            [SupportedOSPlatform("macos")]
            internal static string[] Both() => {|TRH0103:Environment.GetCommandLineArgs()|};

            [SupportedOSPlatform("windows")]
            internal static string[] Windows() => Environment.GetCommandLineArgs();

            internal static string[] ForPlatform() {
                bool mac = OperatingSystem.IsMacOS();
                return mac ? [] : Environment.GetCommandLineArgs();
            }
        }

        [UnsupportedOSPlatform("macos")]
        internal static class Portable {
            internal static Func<string[]> Deferred() => Environment.GetCommandLineArgs;
        }
        """);

    [Fact]
    public Task AnAssemblyExclusionReachesNestedTypes()
        => VerifyAnalyzerAsync("""
        using System;
        using System.Runtime.Versioning;
        using Rhino.PlugIns;

        [assembly: UnsupportedOSPlatform("macos")]

        internal sealed class Extension : PlugIn;

        internal static class Host {
            internal static class Startup {
                internal static string[] Arguments() => Environment.GetCommandLineArgs();
            }
        }
        """);

    [Fact]
    public Task AConsoleHostOwnsItsArgumentsButCannotDockAMacView()
        => VerifyAsync(new() {
            TestState = { OutputKind = OutputKind.ConsoleApplication },
            TestCode = """
                using System;
                using Rhino.Display;

                internal static class Host {
                    public static void Main() => Console.WriteLine(Environment.GetCommandLineArgs().Length);
                    internal static void Dock(RhinoView view) => {|TRH0103:view.Floating = false|};
                }
                """,
        });

    [Fact]
    public Task AnIsolatedBodyStillRunsInTheHost()
        => VerifyAsync(new() {
            GlobalConfig = "is_global = true\nbuild_property.RhinoPlugInRole = Body",
            TestCode = """
                internal static class Startup {
                    internal static string[] Read() => {|TRH0103:System.Environment.GetCommandLineArgs()|};
                }
                """,
        });
}
