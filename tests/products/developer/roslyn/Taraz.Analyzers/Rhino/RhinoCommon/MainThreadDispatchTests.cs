extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

public sealed class MainThreadDispatchTests : CSharpAnalyzerVerifier<HostModeRule> {
    public static TheoryData<string> WorkerConditions => new() {
        "RhinoApp.InvokeRequired",
        "!RhinoApp.IsOnMainThread",
    };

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
