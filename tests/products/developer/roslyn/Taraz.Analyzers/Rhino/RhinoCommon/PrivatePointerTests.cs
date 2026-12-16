extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PrivatePointerTests : CSharpAnalyzerVerifier<PrivatePointerRule> {
    [Fact]
    public Task ReportsAPointerAccessorASelectionTypeNameAndANativeImport() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Reflection;
        using System.Runtime.CompilerServices;
        using System.Runtime.InteropServices;
        using Rhino.Geometry;
        using Rhino.PlugIns;

        internal static class Native {
            [UnsafeAccessor(UnsafeAccessorKind.Method)]
            private static extern nint {|#0:ConstPointer|}(GeometryBase geometry);

            [DllImport("rhcommon_c")]
            private static extern void {|#1:ON_Mesh_Compact|}(nint mesh);

            internal static Type? Selections() => Type.GetType({|#2:"Commands.ViewModels.NamedSelectionsViewModel, Commands"|});

            internal static FieldInfo? Identity() => typeof(PlugIn).GetField({|#3:"m_id"|}, BindingFlags.NonPublic | BindingFlags.Instance);
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("ConstPointer", "Interop.NativeGeometryConstPointer"),
        Diagnostic().WithLocation(1).WithArguments("ON_Mesh_Compact", "Rhino.Runtime.Interop"),
        Diagnostic().WithLocation(2).WithArguments("Commands.ViewModels.NamedSelectionsViewModel, Commands", "RhinoDoc.NamedSelections"),
        Diagnostic().WithLocation(3).WithArguments("m_id", "PlugIn.Id"));

    [Fact]
    public Task KeepsAnAccessorWithNoPublicCounterpartAndAPointerTheCallerWrites() => VerifyAnalyzerAsync(
        """
        using System.Runtime.CompilerServices;
        using Rhino.Display;
        using Rhino.DocObjects;

        internal static class Native {
            [UnsafeAccessor(UnsafeAccessorKind.Method)]
            private static extern nint ConstPointer(DisplayModeDescription mode);

            [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_pRhinoObject")]
            private static extern ref nint Owned(RhinoObject made);

            internal static nint Mode(DisplayModeDescription mode) => ConstPointer(mode);

            internal static void Release(RhinoObject made) => Owned(made) = 0;
        }
        """);

    [Fact]
    public Task KeepsAFieldNoSameNamedPublicMemberReturns() => VerifyAnalyzerAsync(
        """
        using System.Runtime.CompilerServices;
        using Rhino.Render;

        internal static class Native {
            [UnsafeAccessor(UnsafeAccessorKind.Field)]
            private static extern ref int RuntimeSerialNumber(RenderContent content);

            internal static bool Live(RenderContent content) => RuntimeSerialNumber(content) > 0;
        }
        """);
}
