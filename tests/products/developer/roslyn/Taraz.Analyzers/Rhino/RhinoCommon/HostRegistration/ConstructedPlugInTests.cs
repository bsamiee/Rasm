using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.Rhino.RhinoCommon;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon.HostRegistration;

public sealed class ConstructedPlugInTests : CodeFixVerifier<ConstructedPlugInRule, RhinoCodeFix, CSharpCodeFixTest<ConstructedPlugInRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task GenericFactoriesStillEnterTheHostOwnedConstructor()
        => VerifyAnalyzerAsync("""
        using System;
        using Rhino.PlugIns;

        internal abstract class Extension : PlugIn;
        internal sealed class Shell : Extension;

        internal static class Loads {
            internal static Shell Make() => {|#0:new()|};
            internal static T Construct<T>() where T : Extension, new() => {|TRZ2047:new T()|};
            internal static T Activate<T>() where T : PlugIn, new() => {|TRZ2047:Activator.CreateInstance<T>()|};
            internal static object? Activate() => {|TRZ2047:Activator.CreateInstance(typeof(Shell))|};
            internal static object? ActivateFromType() {
                Type type = typeof(Shell);
                return {|TRZ2047:Activator.CreateInstance(type)|};
            }
            internal static object? ActivateFromCaller(Type type) => Activator.CreateInstance(type);
            internal static T Plain<T>() where T : new() => Activator.CreateInstance<T>();
            internal static PlugIn? Loaded(Guid id) => PlugIn.Find(id);
            internal static Lazy<PlugIn?> Deferred(Guid id) => new(() => PlugIn.Find(id));
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("new()"));
}
