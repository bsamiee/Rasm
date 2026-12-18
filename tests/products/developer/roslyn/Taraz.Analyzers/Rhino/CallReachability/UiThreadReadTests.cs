using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.Rhino;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.CallReachability;

public sealed class UiThreadReadTests : CodeFixVerifier<UiThreadReadRule, RhinoCodeFix, CSharpCodeFixTest<UiThreadReadRule, RhinoCodeFix>, DefaultVerifier> {
    private const string Components = """
        using System.Threading.Tasks;
        using Eto.Forms;
        using Grasshopper2.Components;
        using Grasshopper2.Doc;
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

    [Fact]
    public Task OnlyTheLastThreadingAssignmentOnEveryPathCanProtectARead()
        => VerifyAnalyzerAsync(Components + """
        internal sealed class Reassigned : Interactive {
            internal Reassigned() => Threading = ThreadingState.SingleThreaded;
            protected override void Process(IDataAccess access) => _ = {|TRZ2301:RhinoDoc.ActiveDoc|};
        }

        internal sealed class Conditional : Solver {
            internal Conditional(bool interactive) {
                if (interactive) Threading = ThreadingState.UiSingleThreaded;
            }

            protected override void Process(IDataAccess access) => _ = {|TRZ2301:RhinoDoc.ActiveDoc|};
        }

        internal sealed class OtherReceiver : Solver {
            internal OtherReceiver(Component other) => other.Threading = ThreadingState.UiSingleThreaded;
            protected override void Process(IDataAccess access) => _ = {|TRZ2301:RhinoDoc.ActiveDoc|};
        }

        internal sealed class Chained : Solver {
            internal Chained() : this(0) { }
            private Chained(int index) => (Threading, Index) = (ThreadingState.UiSingleThreaded, index);
            internal int Index { get; }
            protected override void Process(IDataAccess access) => _ = RhinoDoc.ActiveDoc;
        }
        """);

    [Fact]
    public Task PreprocessingCanChangeTheThreadBeforeASolveBegins()
        => VerifyAnalyzerAsync(Components + """
        internal sealed class Prepared : Solver {
            protected override void PreProcess(Solution solution) => Threading = ThreadingState.UiSingleThreaded;
            protected override void Process(IDataAccess access) => _ = RhinoDoc.ActiveDoc;
        }

        internal sealed class Reassigned : Interactive {
            protected override void PreProcess(Solution solution) {
                _ = RhinoDoc.ActiveDoc;
                Threading = ThreadingState.SingleThreaded;
            }

            protected override void Process(IDataAccess access) => _ = {|TRZ2301:RhinoDoc.ActiveDoc|};
        }
        """);

    [Fact]
    public Task AnInheritedProcessCanServeBothWorkerAndUiComponents()
        => VerifyAnalyzerAsync(Components + """
        internal abstract class Shared : Interactive {
            protected override void Process(IDataAccess access) => Read();
            private static void Read() => _ = {|TRZ2301:RhinoDoc.ActiveDoc|};
        }

        internal sealed class Ui : Shared;

        internal sealed class Worker : Shared {
            internal Worker() => Threading = ThreadingState.SingleThreaded;
        }
        """);

    [Fact]
    public Task AThreadPoolHandoffEndsTheUiGuaranteeAndDispatchRestoresIt()
        => VerifyAnalyzerAsync(Components + """
        internal sealed class Preview(Label label) : Interactive {
            protected override void Process(IDataAccess access) {
                access.SetItem(0, label.Text);
                _ = Task.Run(() => {
                    _ = {|TRZ2301:label.Text|};
                    Application.Instance.Invoke(() => access.SetItem(1, label.Text));
                });
            }
        }

        internal sealed class Labelled(Label label) : Solver {
            protected override void Process(IDataAccess access) => access.SetItem(0, {|TRZ2301:label.Text|});
        }
        """);

    [Fact]
    public Task DispatchProtectsOnlyTheDeferredCallbackUntilItsNextWorkerHandoff()
        => new CSharpCodeFixTest<UiThreadReadRule, RhinoCodeFix> {
            GlobalConfig = """
                is_global = true
                taraz.ui_effects = O:Dispatch.OnMainThread
                """,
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
                        _ = IO.pure({|TRZ2301:label.Text|}).OnMainThread;
                        _ = IO.lift(() => {|TRZ2301:label.Text|});
                        _ = IO.lift(() => Task.Run(() => {|TRZ2301:label.Text|})).OnMainThread;
                    }

                    private string Read() => label.Text;

                    private System.Func<string> Capture() {
                        string text = {|TRZ2301:label.Text|};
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
                Application.Instance.AsyncInvoke(() => System.Threading.Tasks.Task.Run(() => {|TRZ2301:_label.Text|} = "worker"));
            };
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("Text", "an Eto control"));
}
