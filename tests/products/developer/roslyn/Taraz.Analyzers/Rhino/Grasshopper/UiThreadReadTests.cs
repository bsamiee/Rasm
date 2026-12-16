extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.Grasshopper;

public sealed class UiThreadReadTests : CSharpAnalyzerVerifier<UiThreadReadRule> {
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
    public Task AnimationProgressMustDispatchAControlUpdate()
        => VerifyAnalyzerAsync("""
        using Eto.Forms;
        using Grasshopper2.Animation;

        internal sealed class Animated {
            private readonly Label _label = new();

            internal Animated(AnimationServer server) => server.Progress += (_, _) => {
                {|#0:_label.Text|} = "frame";
                Application.Instance.AsyncInvoke(() => _label.Text = "ready");
            };
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("Text", "an Eto control"));
}
