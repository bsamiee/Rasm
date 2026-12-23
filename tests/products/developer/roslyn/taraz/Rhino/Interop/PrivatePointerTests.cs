using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino;
using Taraz.Rhino.Interop;
using Xunit;

namespace Taraz.Tests.Rhino.Interop;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PrivatePointerTests : CodeFixVerifier<PrivatePointerRule, RhinoCodeFix, CSharpCodeFixTest<PrivatePointerRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task LookingUpAFieldDoesNotReadItsValue()
        => VerifyAnalyzerAsync("""
        using System;
        using System.Reflection;
        using Rhino.PlugIns;

        internal static class Identity {
            private const BindingFlags Flags = BindingFlags.NonPublic | BindingFlags.Instance;

            internal static FieldInfo? Metadata() => typeof(PlugIn).GetField("m_id", Flags);

            internal static Guid Read(PlugIn plugin) {
                FieldInfo field = typeof(PlugIn).GetField({|#0:"m_" + "id"|}, Flags)!;
                return (Guid)field.GetValue(plugin)!;
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("m_id", "PlugIn.Id"));

    [Fact]
    public Task AReadOnlyPointerReplacesOnlyTheMatchingHostAccess()
        => VerifyAnalyzerAsync("""
        using System.Runtime.CompilerServices;
        using Rhino.Display;
        using Rhino.DocObjects;
        using Rhino.Geometry;
        using Rhino.Runtime;

        internal static class Native {
            [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "ConstPointer")]
            private static extern nint Read(CommonObject geometry);

            internal static nint ReadGeometry(GeometryBase geometry) => {|#0:Read(geometry)|};

            [UnsafeAccessor(UnsafeAccessorKind.Method)]
            private static extern nint ConstPointer(DisplayModeDescription mode);

            [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_pRhinoObject")]
            private static extern ref nint Owned(RhinoObject made);

            internal static void Release(RhinoObject made) => Owned(made) = 0;
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("ConstPointer", "Interop.NativeGeometryConstPointer"));

    [Fact]
    public Task AnImportUsesTheNativeEntryPointAndItsLibrary()
        => VerifyAnalyzerAsync("""
        using System.Runtime.InteropServices;

        internal static class Native {
            [DllImport("rhcommon_c", EntryPoint = "ON_Mesh_Compact")]
            private static extern void {|#0:Compact|}(nint mesh);

            [DllImport("external", EntryPoint = "ON_Mesh_Compact")]
            private static extern void CompactOther(nint mesh);
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("ON_Mesh_Compact", "Mesh.Compact"));

    [Fact]
    public Task OnlyTheCommandsAssemblyProvidesRhinosPrivateNamedSelections()
        => VerifyAnalyzerAsync("""
        using System;

        internal static class Selections {
            internal static Type? Host() => Type.GetType({|TRH0403:"Commands.ViewModels.NamedSelectionsViewModel, Commands"|});
            internal static Type? Local() => Type.GetType("Commands.ViewModels.NamedSelectionsViewModel, Local");
        }
        """);
}
