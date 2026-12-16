extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class UnrecordedEditTests : CSharpAnalyzerVerifier<UnrecordedEditRule> {
    [Fact]
    public Task ReportsADocumentWriteReachedFromAMouseMethod() => VerifyAnalyzerAsync(
        """
        using Rhino;
        using Rhino.Geometry;
        using Rhino.UI;

        internal sealed class Marker(Plane plane, RhinoDoc document) : RotationGripUserInterfaceObject(plane, 1.0) {
            protected override void OnMouseDown(MouseState mouse) => _ = {|#0:document.Objects.AddPoint(Point3d.Origin)|};

            protected override void OnRotationDrag(double angle, MouseState mouse) => Moved(angle);

            private void Moved(double angle) => _ = {|#1:document.Objects.AddPoint(new Point3d(angle, 0.0, 0.0))|};
        }

        internal static class Knobs {
            internal static void Wired(UserInterfaceSlider slider, RhinoDoc document) => slider.ValueChanged += (_, _) => _ = {|#2:document.Objects.AddPoint(Point3d.Origin)|};
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("document.Objects.AddPoint(Point3d.Origin)", "Marker.OnMouseDown"),
        Diagnostic().WithLocation(1).WithArguments("document.Objects.AddPoint(new Point3d(angle, 0.0, 0.0))", "Marker.OnRotationDrag"),
        Diagnostic().WithLocation(2).WithArguments("document.Objects.AddPoint(Point3d.Origin)", "UserInterfaceSlider.ValueChanged"));

    [Fact]
    public Task KeepsWritesInOnRunCommandAndBetweenUndoRecordBounds() => VerifyAnalyzerAsync(
        """
        using System;
        using Rhino;
        using Rhino.Commands;
        using Rhino.Geometry;
        using Rhino.UI;

        internal sealed class Marker(Plane plane, RhinoDoc document) : RotationGripUserInterfaceObject(plane, 1.0) {
            protected override void OnMouseUp(MouseState mouse) => RunCommand(mouse);

            protected override Result OnRunCommand(RhinoDoc doc, RunMode mode, MouseState mouse)
                => doc.Objects.AddPoint(Point3d.Origin) == Guid.Empty ? Result.Failure : Result.Success;

            protected override void OnMouseDoubleClick(MouseState mouse) {
                uint record = document.BeginUndoRecord("Mark");
                _ = document.Objects.AddPoint(Point3d.Origin);
                _ = document.EndUndoRecord(record);
            }
        }
        """);
}
