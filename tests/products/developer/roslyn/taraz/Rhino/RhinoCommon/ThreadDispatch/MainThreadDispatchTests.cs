using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino.RhinoCommon;
using Xunit;

namespace Taraz.Tests.Rhino.RhinoCommon.ThreadDispatch;

public sealed class MainThreadDispatchTests : CodeFixVerifier<HostModeRule, RhinoCodeFix, CSharpCodeFixTest<HostModeRule, RhinoCodeFix>, DefaultVerifier> {
    public static TheoryData<string> WorkerConditions
        => [
            "RhinoApp.InvokeRequired",
            "!RhinoApp.IsOnMainThread",
        ];

    [Theory]
    [MemberData(nameof(WorkerConditions))]
    public Task OnlyTheWorkerBranchNeedsToDispatchTheMessagePump(string worker)
        => VerifyAnalyzerAsync($$"""
        using System;
        using Rhino;
        using Rhino.Runtime;
        using Rhino.Runtime.InProcess;

        internal static class Host {
            internal static void Pump(RhinoCore core) {
                bool dispatch = {{worker}};
                if (!dispatch) {
                    core.DoEvents();
                    return;
                }

                RhinoApp.InvokeOnUiThread((Action)(() => core.DoEvents()));
                if (HostUtils.RunningAsRhinoInside) {|TRZ2024:core.DoEvents()|};
                else {|TRZ2024:core.RaiseIdle()|};
            }
        }
        """);

    [Fact]
    public Task CreatingACallbackOnAWorkerDoesNotDetermineItsExecutionThread()
        => VerifyAnalyzerAsync("""
        using System;
        using Rhino;
        using Rhino.Runtime.InProcess;

        internal static class Host {
            internal static void Run(RhinoCore core) {
                if (!RhinoApp.InvokeRequired) return;
                Action pump = () => core.DoEvents();
                RhinoApp.InvokeOnUiThread(pump);
                {|TRZ2024:core.DoEvents()|};
            }
        }
        """);
}
