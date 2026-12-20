using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino.CallReachability;
using Xunit;

namespace Taraz.Tests.Rhino.CallReachability;

public sealed class SolveWriteTests : CodeFixVerifier<CallReachabilityRule, RhinoCodeFix, CSharpCodeFixTest<CallReachabilityRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task DispatchingARepeatedSolveToTheUiThreadDoesNotTurnItIntoABake()
        => VerifyAnalyzerAsync("""
        using Grasshopper2.Components;
        using Grasshopper2.UI;
        using Rhino;
        using Rhino.Geometry;

        internal sealed class Preview : Component {
            private readonly RhinoDoc _document;

            internal Preview(RhinoDoc document) : base(Nomen.Empty) {
                Threading = ThreadingState.UiSingleThreaded;
                _document = document;
            }

            protected override void AddInputs(InputAdder inputs) { }
            protected override void AddOutputs(OutputAdder outputs) { }

            protected override void Process(IDataAccess access) {
                access.SetItem(0, Point3d.Origin);
                RhinoApp.InvokeOnUiThread((System.Action)Store);
                _ = {|TRZ2310:RhinoApp.RunScript("_SelNone", false)|};
            }

            private void Store() => _ = {|#0:_document.Objects.AddPoint(Point3d.Origin)|};

            internal void Bake(Point3d point) {
                _ = RhinoApp.RunScript("_SelNone", false);
                _ = _document.Objects.AddPoint(point);
            }
        }
        """,
        Diagnostic("TRZ2310").WithLocation(0).WithArguments("_document.Objects.AddPoint(Point3d.Origin)", "Preview.Process"));
}
