using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino.RhinoCommon;
using Xunit;

namespace Taraz.Tests.Rhino.RhinoCommon.HostMode;

public sealed class AbsentHostReadTests : CodeFixVerifier<HostModeRule, RhinoCodeFix, CSharpCodeFixTest<HostModeRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task ABodyThatTestsForRhinoReadsNativeStateOnlyAfterTheTestSucceeds()
        => VerifyAnalyzerAsync("""
        using System;
        using Rhino;
        using Rhino.Runtime;

        internal static class Sessions {
            internal static bool Early() => {|#0:RhinoApp.IsOnMainThread|} || !HostUtils.RunningInRhino;

            internal static string After() {
                string host = HostUtils.RunningInRhino ? RhinoApp.Name : "none";
                return {|#1:RhinoApp.IsRunningHeadless|} ? "headless" : host;
            }

            internal static bool Tested() => !HostUtils.RunningInRhino || RhinoApp.IsOnMainThread;

            internal static bool Stored(bool enabled) {
                bool isReady = enabled && HostUtils.RunningInRhino;
                if (!isReady) return false;
                return RhinoApp.IsOnMainThread;
            }

            internal static bool Worker() => HostUtils.RunningInRhino || {|#2:RhinoApp.InvokeRequired|};

            internal static Version Managed() => HostUtils.RunningInRhino ? new Version() : RhinoApp.Version;

            internal static bool Caught() {
                if (HostUtils.RunningInRhino) return true;
                try {
                    return RhinoApp.IsOnMainThread;
                } catch (DllNotFoundException) {
                    return false;
                }
            }

            internal static bool Untested() => RhinoApp.IsOnMainThread;
        }
        """,
        Diagnostic("TRZ2055").WithLocation(0).WithArguments("RhinoApp.IsOnMainThread"),
        Diagnostic("TRZ2055").WithLocation(1).WithArguments("RhinoApp.IsRunningHeadless"),
        Diagnostic("TRZ2055").WithLocation(2).WithArguments("RhinoApp.InvokeRequired"));
}
