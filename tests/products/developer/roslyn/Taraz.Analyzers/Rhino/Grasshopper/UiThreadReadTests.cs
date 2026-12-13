using Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.Grasshopper;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class UiThreadReadTests : CSharpAnalyzerVerifier<UiThreadReadAnalyzer> {
    [Fact]
    public Task UsesTheModeOfTheCurrentComponentAtTheStartOfTheSolve()
        => VerifyAnalyzerAsync("""
        using System.Threading.Tasks;
        using System;
        using Grasshopper2.Components;
        using Grasshopper2.Doc;
        using Grasshopper2.UI;
        using Rhino;

        internal abstract class Fixture : Component {
            protected Fixture() : base(Nomen.Empty) { }
            protected override void AddInputs(InputAdder inputs) { }
            protected override void AddOutputs(OutputAdder outputs) { }
        }

        internal sealed class Reassigned : Fixture {
            internal Reassigned() {
                Threading = ThreadingState.UiSingleThreaded;
                Threading = ThreadingState.SingleThreaded;
            }

            protected override void Process(IDataAccess access) => _ = {|#0:RhinoDoc.ActiveDoc|};
        }

        internal sealed class Conditional : Fixture {
            internal Conditional(bool interactive) {
                if (interactive) Threading = ThreadingState.UiSingleThreaded;
            }

            protected override void Process(IDataAccess access) => _ = {|#1:RhinoDoc.ActiveDoc|};
        }

        internal sealed class OtherReceiver : Fixture {
            internal OtherReceiver(Component other) => other.Threading = ThreadingState.UiSingleThreaded;

            protected override void Process(IDataAccess access) => _ = {|#2:RhinoDoc.ActiveDoc|};
        }

        internal abstract class UiBase : Fixture {
            protected UiBase() => Threading = ThreadingState.UiSingleThreaded;
        }

        internal sealed class Inherited : UiBase {
            protected override void Process(IDataAccess access) => _ = RhinoDoc.ActiveDoc;
        }

        internal sealed class Preprocessed : Fixture {
            protected override void PreProcess(Solution solution) => Threading = ThreadingState.UiSingleThreaded;

            protected override void Process(IDataAccess access) => _ = RhinoDoc.ActiveDoc;
        }

        internal sealed class PreprocessReassigned : UiBase {
            protected override void PreProcess(Solution solution) => Threading = ThreadingState.SingleThreaded;

            protected override void Process(IDataAccess access) => _ = {|#3:RhinoDoc.ActiveDoc|};
        }

        internal sealed class Marshalled : Fixture {
            protected override void Process(IDataAccess access) =>
                RhinoApp.InvokeAndWait(() => _ = RhinoDoc.ActiveDoc);
        }

        internal sealed class ThrowsBeforeSettingMode : Fixture {
            private readonly bool _fail;

            internal ThrowsBeforeSettingMode(bool fail) => _fail = fail;

            protected override void PreProcess(Solution solution) {
                if (_fail) throw new InvalidOperationException();
                Threading = ThreadingState.UiSingleThreaded;
            }

            protected override void Process(IDataAccess access) => _ = {|#7:RhinoDoc.ActiveDoc|};
        }

        internal abstract class SharedProcess : UiBase {
            protected override void Process(IDataAccess access) => _ = {|#4:RhinoDoc.ActiveDoc|};
        }

        internal sealed class InheritedWorker : SharedProcess {
            internal InheritedWorker() => Threading = ThreadingState.SingleThreaded;
        }

        internal sealed class WorkerHandoff : UiBase {
            protected override void Process(IDataAccess access) =>
                _ = Task.Run(static () => {|#5:RhinoDoc.ActiveDoc|});
        }

        internal sealed class SourceHelper : Fixture {
            protected override void Process(IDataAccess access) => Read();
            private static void Read() => _ = {|#6:RhinoDoc.ActiveDoc|};
        }

        internal sealed class Chained : Fixture {
            internal Chained() : this(true) { }
            private Chained(bool explicitMode) => Threading = ThreadingState.UiSingleThreaded;
            protected override void Process(IDataAccess access) => _ = RhinoDoc.ActiveDoc;
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("ActiveDoc", "the Rhino document"),
        Diagnostic().WithLocation(1).WithArguments("ActiveDoc", "the Rhino document"),
        Diagnostic().WithLocation(2).WithArguments("ActiveDoc", "the Rhino document"),
        Diagnostic().WithLocation(3).WithArguments("ActiveDoc", "the Rhino document"),
        Diagnostic().WithLocation(4).WithArguments("ActiveDoc", "the Rhino document"),
        Diagnostic().WithLocation(5).WithArguments("ActiveDoc", "the Rhino document"),
        Diagnostic().WithLocation(6).WithArguments("ActiveDoc", "the Rhino document"),
        Diagnostic().WithLocation(7).WithArguments("ActiveDoc", "the Rhino document"));
}
