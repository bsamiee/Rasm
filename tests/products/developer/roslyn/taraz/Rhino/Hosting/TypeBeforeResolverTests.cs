using Taraz.Rhino.Execution;
using Xunit;

namespace Taraz.Tests.Rhino.Hosting;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TypeBeforeResolverTests : RhinoRuleTest<CallReachabilityRule> {
    [Theory]
    [InlineData("return context.LoadFromAssemblyPath(Path.Combine(Root, name.Name + \".dll\"));", "typeof(RhinoDoc)")]
    [InlineData("if (name.Name != \"RhinoCommon\") return null; return context.LoadFromAssemblyPath(\"/sdk/RhinoCommon.dll\");", "typeof(RhinoDoc)")]
    [InlineData("var file = name.Name + \".dll\"; var loaded = context.LoadFromAssemblyPath(Path.Combine(Root, file)); return loaded;", "typeof(RhinoDoc)")]
    [InlineData("var other = new System.Reflection.AssemblyName(\"Other\"); return context.LoadFromAssemblyPath(Path.Combine(Root, other.Name + \".dll\"));", "{|TRH0113:typeof(RhinoDoc)|}")]
    [InlineData("context.LoadFromAssemblyPath(Path.Combine(Root, name.Name + \".dll\")); return null;", "{|TRH0113:typeof(RhinoDoc)|}")]
    [InlineData("return context.LoadFromAssemblyPath(Path.Combine(Root, name.Name!, \"Other.dll\"));", "{|TRH0113:typeof(RhinoDoc)|}")]
    [InlineData("if (name.Name == \"RhinoCommon\") return null; return context.LoadFromAssemblyPath(\"/sdk/RhinoCommon.dll\");", "{|TRH0113:typeof(RhinoDoc)|}")]
    [InlineData("return context.LoadFromAssemblyPath(\"RhinoCommon.dll\");", "{|TRH0113:typeof(RhinoDoc)|}")]
    [InlineData("name = new System.Reflection.AssemblyName(\"Other\"); return context.LoadFromAssemblyPath(Path.Combine(Root, name.Name + \".dll\"));", "{|TRH0113:typeof(RhinoDoc)|}")]
    [InlineData("name.Name = \"Other\"; return context.LoadFromAssemblyPath(Path.Combine(Root, name.Name + \".dll\"));", "{|TRH0113:typeof(RhinoDoc)|}")]
    [InlineData("if (name.Name is not \"RhinoCommon\") return null; return context.LoadFromAssemblyPath(\"/sdk/RhinoCommon.dll\");", "typeof(RhinoDoc)")]
    [InlineData("if (string.Equals(name.Name, \"RhinoCommon\", System.StringComparison.Ordinal)) return null; return context.LoadFromAssemblyPath(\"/sdk/RhinoCommon.dll\");", "{|TRH0113:typeof(RhinoDoc)|}")]
    [InlineData("var path = Path.Combine(Root, name.Name + \".dll\"); return File.Exists(path) ? context.LoadFromAssemblyPath(path) : null;", "typeof(RhinoDoc)")]
    public Task AResolverHasToReturnTheRequestedFile(string handler, string reference)
        => VerifySourceAsync($$"""
            using System.IO;
            using System.Runtime.Loader;
            using Rhino;
            using RhinoInside;
            internal static class Startup {
                private const string Root = "/sdk";

                static Startup() {
                    AssemblyLoadContext.Default.Resolving += (context, name) => { {{handler}} };
                }
                internal static void Start() {
                    Resolver.Initialize(Root);
                    _ = {{reference}};
                }
            }
            """);
}
