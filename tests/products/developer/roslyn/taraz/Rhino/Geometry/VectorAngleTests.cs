using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino;
using Taraz.Rhino.Geometry;
using Xunit;

namespace Taraz.Tests.Rhino.Geometry;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class VectorAngleTests : CodeFixVerifier<VectorAngleRule, RhinoCodeFix, CSharpCodeFixTest<VectorAngleRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task TheShortcutMustUnitizeCopiesInOrderAndKeepTheFailureSentinel()
        => VerifyCodeFixAsync("""
        using System;
        using Rhino;
        using Rhino.Geometry;

        internal static class Angles {
            internal static double Between(Func<Vector3d> next, Vector3d direction) {
                {|TRH0303:Vector3d first = next();
                Vector3d second = direction;
                double result;
                result = first.Unitize() && second.Unitize()
                    ? double.Acos(Math.Clamp(Vector3d.Multiply(first, second), -1d, 1d))
                    : RhinoMath.UnsetValue;
                return result;|}
            }
        }
        """,
        """
        using System;
        using Rhino;
        using Rhino.Geometry;

        internal static class Angles {
            internal static double Between(Func<Vector3d> next, Vector3d direction) {
                return Vector3d.VectorAngle(next(), direction);
            }
        }
        """);

    [Fact]
    public Task AShadowingTypeCannotCaptureTheReplacementCall()
        => VerifyCodeFixAsync("""
        using System;
        using Rhino;

        internal static class Angles {
            private static class Vector3d {
                internal static double VectorAngle(Rhino.Geometry.Vector3d a, Rhino.Geometry.Vector3d b) => a * b;
            }

            internal static double Between(Rhino.Geometry.Vector3d a, Rhino.Geometry.Vector3d b) {
                {|TRH0303:Rhino.Geometry.Vector3d first = a;
                Rhino.Geometry.Vector3d second = b;
                return first.Unitize() && second.Unitize()
                    ? Math.Acos(Math.Clamp(first * second, -1d, 1d))
                    : RhinoMath.UnsetValue;|}
            }
        }
        """,
        """
        using System;
        using Rhino;

        internal static class Angles {
            private static class Vector3d {
                internal static double VectorAngle(Rhino.Geometry.Vector3d a, Rhino.Geometry.Vector3d b) => a * b;
            }

            internal static double Between(Rhino.Geometry.Vector3d a, Rhino.Geometry.Vector3d b) {
                return Rhino.Geometry.Vector3d.VectorAngle(a, b);
            }
        }
        """);

    [Fact]
    public Task ZeroVectorsAndUnnormalizedDotProductsHaveDifferentFailureValues()
        => VerifyAnalyzerAsync("""
        using System;
        using Rhino.Geometry;

        internal static class Angles {
            internal static double Between(Vector3d a, Vector3d b) {
                Vector3d first = a;
                Vector3d second = b;
                return first.Unitize() && second.Unitize()
                    ? Math.Acos(Math.Clamp(first * second, -1d, 1d))
                    : double.NaN;
            }

            internal static double Arc(Vector3d a, Vector3d b) => Math.Acos(a * b);
        }
        """);
}
