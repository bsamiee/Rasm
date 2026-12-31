using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino;
using Taraz.Rhino.Execution;
using Xunit;

namespace Taraz.Tests.Rhino.Grasshopper.Solutions;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class UiThreadReadTests : CodeFixVerifier<CallReachabilityRule, RhinoCodeFix, CSharpCodeFixTest<CallReachabilityRule, RhinoCodeFix>, DefaultVerifier> {
    private const string Components = """
        using System.Threading.Tasks;
        using Eto.Forms;
        using Grasshopper2.Components;
        using Grasshopper2.Doc;
        using Grasshopper2.Extensions;
        using Grasshopper2.UI;
        using Rhino;

        internal abstract class Solver() : Component(Nomen.Empty) {
            protected override void AddInputs(InputAdder inputs) { }
            protected override void AddOutputs(OutputAdder outputs) { }
        }

        internal abstract class Interactive : Solver {
            protected Interactive() => Threading = ThreadingState.UiSingleThreaded;
        }

        """;

    // --- [THREADING]

    [Fact]
    public Task OnlyTheLastThreadingAssignmentOnEveryPathCanProtectARead()
        => VerifyAnalyzerAsync(Components + """
        internal sealed class Reassigned : Interactive {
            internal Reassigned() => Threading = ThreadingState.SingleThreaded;
            protected override void Process(IDataAccess access) => _ = {|TRH0601:RhinoDoc.ActiveDoc|};
        }

        internal sealed class Conditional : Solver {
            internal Conditional(bool interactive) {
                if (interactive) Threading = ThreadingState.UiSingleThreaded;
            }

            protected override void Process(IDataAccess access) => _ = {|TRH0601:RhinoDoc.ActiveDoc|};
        }

        internal sealed class OtherReceiver : Solver {
            internal OtherReceiver(Component other) => other.Threading = ThreadingState.UiSingleThreaded;
            protected override void Process(IDataAccess access) => _ = {|TRH0601:RhinoDoc.ActiveDoc|};
        }

        internal sealed class Chained : Solver {
            internal Chained() : this(0) { }
            private Chained(int index) => (Threading, Index) = (ThreadingState.UiSingleThreaded, index);
            internal int Index { get; }
            protected override void Process(IDataAccess access) {
                if (access.Iterations > 1) _ = RhinoDoc.ActiveDoc;
            }
        }
        """);

    [Fact]
    public Task PreprocessingCanChangeTheThreadBeforeASolveBegins()
        => VerifyAnalyzerAsync(Components + """
        internal sealed class Prepared : Solver {
            protected override void PreProcess(Solution solution) => Threading = ThreadingState.UiSingleThreaded;
            protected override void Process(IDataAccess access) {
                if (access.Iterations is > 1) _ = RhinoDoc.ActiveDoc;
            }
        }

        internal sealed class Reassigned : Interactive {
            protected override void PreProcess(Solution solution) {
                _ = {|TRH0601:RhinoDoc.ActiveDoc|};
                Threading = ThreadingState.SingleThreaded;
            }

            protected override void Process(IDataAccess access) => _ = {|TRH0601:RhinoDoc.ActiveDoc|};
        }
        """);

    [Fact]
    public Task AnInheritedProcessCanServeBothWorkerAndUiComponents()
        => VerifyAnalyzerAsync(Components + """
        internal abstract class Shared : Interactive {
            protected override void Process(IDataAccess access) {
                if (access.Iterations != 1) Read();
            }
            private static void Read() => _ = {|TRH0601:RhinoDoc.ActiveDoc|};
        }

        internal sealed class Ui : Shared;

        internal sealed class Worker : Shared {
            internal Worker() => Threading = ThreadingState.SingleThreaded;
        }
        """);

    // --- [DISPATCH]

    [Fact]
    public Task AThreadPoolHandoffEndsTheUiGuaranteeAndDispatchRestoresIt()
        => VerifyAnalyzerAsync(Components + """
        internal sealed class Preview(Label label) : Interactive {
            protected override void Process(IDataAccess access) {
                if (access.Iterations > 1) access.SetItem(0, label.Text);
                _ = Task.Run(() => {
                    _ = {|TRH0601:label.Text|};
                    Application.Instance.Invoke(() => access.SetItem(1, label.Text));
                    label.DelayedInvoke(() => access.SetItem(2, label.Text));
                });
            }
        }

        internal sealed class Labelled(Label label) : Solver {
            protected override void Process(IDataAccess access) => access.SetItem(0, {|TRH0601:label.Text|});
        }
        """);

    [Fact]
    public Task DispatchProtectsOnlyTheDeferredCallbackUntilItsNextWorkerHandoff()
        => new CSharpCodeFixTest<CallReachabilityRule, RhinoCodeFix> {
            TestState = { AdditionalFiles = { ("/MemberRoles.Fixture.txt", "O:Dispatch.OnMainThread;UiDispatch") } },
            TestCode = "using LanguageExt;\n" + Components + """
                internal static class Dispatch {
                    extension<T>(IO<T> work) {
                        internal IO<T> OnMainThread => IO.lift(() => Application.Instance.Invoke(() => work.Run()));
                    }
                }

                internal sealed class Preview(Label label) : Solver {
                    protected override void Process(IDataAccess access) {
                        _ = IO.lift(() => label.Text).OnMainThread;
                        _ = IO.lift(Read).OnMainThread;
                        _ = IO.lift(Capture()).OnMainThread;
                        _ = IO.pure({|TRH0601:label.Text|}).OnMainThread;
                        _ = IO.lift(() => {|TRH0601:label.Text|});
                        _ = IO.lift(() => Task.Run(() => {|TRH0601:label.Text|})).OnMainThread;
                    }

                    private string Read() => label.Text;

                    private System.Func<string> Capture() {
                        string text = {|TRH0601:label.Text|};
                        return () => text;
                    }
                }
                """,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task AnimationProgressMustDispatchAControlUpdate()
        => VerifyAnalyzerAsync("""
        using Eto.Forms;
        using Grasshopper2.Animation;

        internal sealed class Animated {
            private readonly Label _label = new();

            internal Animated(AnimationServer server) => server.Progress += (_, _) => {
                {|#0:_label.Text|} = "frame";
                Application.Instance.AsyncInvoke(() => _label.Text = "ready");
                Application.Instance.AsyncInvoke(() => System.Threading.Tasks.Task.Run(() => {|TRH0601:_label.Text|} = "worker"));
            };
        }
        """,
        Diagnostic("TRH0601").WithLocation(0).WithArguments("Text", "an Eto control"));
}
