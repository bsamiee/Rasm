using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino;
using Taraz.Rhino.Hosting;
using Xunit;

namespace Taraz.Tests.Rhino.Hosting;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ConstructedPlugInTests : CodeFixVerifier<HostRegistrationRule, RhinoCodeFix, CSharpCodeFixTest<HostRegistrationRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task GenericFactoriesStillEnterTheHostOwnedConstructor()
        => VerifyAnalyzerAsync("""
        using System;
        using Rhino.PlugIns;

        internal abstract class Extension : PlugIn;
        internal sealed class Shell : Extension;

        internal static class Loads {
            internal static Shell Make() => {|#0:new()|};
            internal static T Construct<T>() where T : Extension, new() => {|TRH0111:new T()|};
            internal static T Activate<T>() where T : PlugIn, new() => {|TRH0111:Activator.CreateInstance<T>()|};
            internal static object? Activate() => {|TRH0111:Activator.CreateInstance(typeof(Shell))|};
            internal static object? ActivateFromType() {
                Type type = typeof(Shell);
                return {|TRH0111:Activator.CreateInstance(type)|};
            }
            internal static object? ActivateFromCaller(Type type) => Activator.CreateInstance(type);
            internal static T Plain<T>() where T : new() => Activator.CreateInstance<T>();
            internal static PlugIn? Loaded(Guid id) => PlugIn.Find(id);
            internal static Lazy<PlugIn?> Deferred(Guid id) => new(() => PlugIn.Find(id));
        }
        """,
        Diagnostic("TRH0111").WithLocation(0).WithArguments("new()"));
}
