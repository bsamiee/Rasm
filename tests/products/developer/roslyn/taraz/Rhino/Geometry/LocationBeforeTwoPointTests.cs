using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino;
using Taraz.Rhino.Documents;
using Xunit;

namespace Taraz.Tests.Rhino.Geometry;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LocationBeforeTwoPointTests : CodeFixVerifier<InvalidatedValueRule, RhinoCodeFix, CSharpCodeFixTest<InvalidatedValueRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task EverySuccessfulProjectionMustRestoreTheAffectedCamera()
        => VerifyAnalyzerAsync("""
        using Rhino.Display;
        using Rhino.Geometry;

        internal static class Views {
            internal static bool PartialRestore(RhinoViewport camera, Point3d position, RhinoViewport other) {
                RhinoViewport alias = camera;
                alias.SetCameraLocation(position, true);
                bool changed = {|#0:camera.ChangeToTwoPointPerspectiveProjection(10)|};
                if (changed) other.SetCameraLocation(position, true);
                return changed;
            }

            internal static bool FailedOnly(RhinoViewport camera, Point3d position) {
                camera.SetCameraLocation(position, true);
                bool changed = {|TRH0301:camera.ChangeToTwoPointPerspectiveProjection(10)|};
                if (!changed) camera.SetCameraLocation(position, true);
                return changed;
            }

            internal static bool MainViewport(RhinoView view, Point3d position) {
                view.MainViewport.SetCameraLocation(position, true);
                return {|#1:view.MainViewport.ChangeToTwoPointPerspectiveProjection(10)|};
            }

            internal static bool Unrestored(RhinoViewport camera, Point3d position, bool quiet) {
                camera.SetCameraLocation(position, true);
                bool changed = {|TRH0301:camera.ChangeToTwoPointPerspectiveProjection(10)|};
                if (!changed) return false;
                if (quiet) return true;
                camera.SetCameraLocation(position, true);
                return true;
            }
        }
        """,
        Diagnostic("TRH0301").WithLocation(0).WithArguments("camera"),
        Diagnostic("TRH0301").WithLocation(1).WithArguments("view.MainViewport"));

    [Fact]
    public Task OnlyPathsThatMoveAndReprojectTheSameCameraNeedRestoration()
        => VerifyAnalyzerAsync("""
        using Rhino.Display;
        using Rhino.Geometry;

        internal static class Views {
            internal static bool Distinct(RhinoViewport camera, RhinoViewport other, Point3d position) {
                RhinoViewport selected = camera;
                selected.SetCameraLocation(position, true);
                selected = other;
                return selected.ChangeToTwoPointPerspectiveProjection(10);
            }

            internal static bool Restored(RhinoViewport camera, Point3d position) {
                RhinoViewport alias = camera;
                alias.SetCameraLocation(position, true);
                bool changed = camera.ChangeToTwoPointPerspectiveProjection(10);
                if (changed) alias.SetCameraLocation(position, true);
                return changed;
            }

            internal static bool InSeparateBranches(RhinoViewport camera, Point3d position, bool place) {
                if (!place) return camera.ChangeToTwoPointPerspectiveProjection(10);
                camera.SetCameraLocation(position, true);
                return true;
            }

            internal static bool ConditionalPrior(RhinoViewport camera, Point3d position, bool place) {
                if (place) camera.SetCameraLocation(position, true);
                bool changed = camera.ChangeToTwoPointPerspectiveProjection(10);
                if (place && changed) camera.SetCameraLocation(position, true);
                return changed;
            }
        }
        """);
}
