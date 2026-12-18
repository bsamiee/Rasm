using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.Rhino.RhinoCommon;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon.InvalidatedValue;

public sealed class LocationBeforeTwoPointTests : CodeFixVerifier<LocationBeforeTwoPointRule, RhinoCodeFix, CSharpCodeFixTest<LocationBeforeTwoPointRule, RhinoCodeFix>, DefaultVerifier> {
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
                bool changed = {|TRZ2018:camera.ChangeToTwoPointPerspectiveProjection(10)|};
                if (!changed) camera.SetCameraLocation(position, true);
                return changed;
            }

            internal static bool MainViewport(RhinoView view, Point3d position) {
                view.MainViewport.SetCameraLocation(position, true);
                return {|#1:view.MainViewport.ChangeToTwoPointPerspectiveProjection(10)|};
            }

            internal static bool Unrestored(RhinoViewport camera, Point3d position, bool quiet) {
                camera.SetCameraLocation(position, true);
                bool changed = {|#2:camera.ChangeToTwoPointPerspectiveProjection(10)|};
                if (!changed) return false;
                if (quiet) return true;
                camera.SetCameraLocation(position, true);
                return true;
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("camera"),
        Diagnostic().WithLocation(1).WithArguments("view.MainViewport"),
        Diagnostic().WithLocation(2).WithArguments("camera"));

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
