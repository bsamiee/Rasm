using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino;
using Taraz.Rhino.Execution;
using Xunit;

namespace Taraz.Tests.Rhino.Documents;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class UnrecordedEditTests : CodeFixVerifier<CallReachabilityRule, RhinoCodeFix, CSharpCodeFixTest<CallReachabilityRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task ARecordedCallCannotProtectTheNextCallToTheSameHelper()
        => VerifyAnalyzerAsync("""
        using Rhino;
        using Rhino.Geometry;
        using Rhino.UI;

        internal sealed class Marker(Plane plane, RhinoDoc document) : RotationGripUserInterfaceObject(plane, 1.0) {
            protected override void OnMouseDown(MouseState mouse) {
                using (new RhinoDocUndoRecord(document, "Start")) Place(Point3d.Origin);
                Place(new Point3d(1, 0, 0));
            }

            private void Place(Point3d point) => _ = {|TRH0207:document.Objects.AddPoint(point)|};
        }
        """);

    [Fact]
    public Task AnUndoRecordOnlyCoversWritesBetweenItsBounds()
        => VerifyAnalyzerAsync("""
        using Rhino;
        using Rhino.Geometry;
        using Rhino.UI;

        internal sealed class Marker(Plane plane, RhinoDoc document) : RotationGripUserInterfaceObject(plane, 1.0) {
            protected override void OnMouseDown(MouseState mouse) {
                uint serial = document.BeginUndoRecord("Place");
                if (serial == 0) return;
                try {
                    _ = document.Objects.AddPoint(Point3d.Origin);
                } finally {
                    document.EndUndoRecord(serial);
                }
                _ = {|#0:document.Objects.AddPoint(Point3d.Origin)|};
            }

            protected override void OnRotationDrag(double angle, MouseState mouse) => Moved(angle);

            private void Moved(double angle) => _ = {|#1:document.Objects.AddPoint(new Point3d(angle, 0.0, 0.0))|};
        }

        internal static class Knobs {
            internal static void Wired(UserInterfaceSlider slider, RhinoDoc document) => slider.ValueChanged += (_, _) => _ = {|#2:document.Objects.AddPoint(Point3d.Origin)|};
        }
        """,
        Diagnostic("TRH0207").WithLocation(0).WithArguments("document.Objects.AddPoint(Point3d.Origin)", "Marker.OnMouseDown"),
        Diagnostic("TRH0207").WithLocation(1).WithArguments("document.Objects.AddPoint(new Point3d(angle, 0.0, 0.0))", "Marker.OnRotationDrag"),
        Diagnostic("TRH0207").WithLocation(2).WithArguments("document.Objects.AddPoint(Point3d.Origin)", "UserInterfaceSlider.ValueChanged"));

    [Fact]
    public Task RunCommandRecordsEditsMadeInOnRunCommand()
        => VerifyAnalyzerAsync("""
        using System;
        using Rhino;
        using Rhino.Commands;
        using Rhino.Geometry;
        using Rhino.UI;

        internal sealed class Marker(Plane plane) : RotationGripUserInterfaceObject(plane, 1.0) {
            protected override void OnMouseUp(MouseState mouse) => RunCommand(mouse);

            protected override Result OnRunCommand(RhinoDoc doc, RunMode mode, MouseState mouse)
                => doc.Objects.AddPoint(Point3d.Origin) == Guid.Empty ? Result.Failure : Result.Success;
        }
        """);

    [Fact]
    public Task ARecordOnAnotherDocumentCannotCoverTheTargetEvenInsideAUsingScope()
        => VerifyAnalyzerAsync("""
        using Rhino;
        using Rhino.Geometry;
        using Rhino.UI;

        internal sealed class Marker(Plane plane, RhinoDoc target, RhinoDoc other) : RotationGripUserInterfaceObject(plane, 1.0) {
            protected override void OnMouseDown(MouseState mouse) {
                using RhinoDocUndoRecord record = new(other, "Place");
                _ = other.Objects.AddPoint(Point3d.Origin);
                _ = {|TRH0207:target.Objects.AddPoint(Point3d.Origin)|};
            }
        }
        """);
}
