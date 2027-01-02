using Taraz.Rhino.Hosting;
using Xunit;

namespace Taraz.Tests.Rhino.Hosting;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ConstructedPlugInTests : RhinoRuleTest<HostRegistrationRule> {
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

    [Fact]
    public Task TheHostFactoryAlsoBypassesNormalLoading()
        => VerifySourceAsync("""
            using Rhino.PlugIns;
            using Rhino.Runtime;

            internal static class Creation {
                internal static void Open<T>() where T : PlugIn {
                    var type = typeof(T);
                    {|TRH0111:HostUtils.CreatePlugIn(type, false)|};
                    HostUtils.CreatePlugIn(typeof(string), false);
                }
            }
            """);

    [Fact]
    public Task HostMetadataArrivesAfterTheConstructorAndItsDirectHelpers()
        => VerifySourceAsync("""
            using Rhino.PlugIns;
            using System;

            internal sealed class Extension : PlugIn {
                private readonly Guid key;
                private readonly Guid corrected;
                internal Extension(PlugIn other) {
                    var self = this;
                    key = {|TRH0114:self.Id|};
                    corrected = Id;
                    corrected = Guid.NewGuid();
                    _ = {|TRH0114:Name|}.Length;
                    _ = Assembly?.FullName;
                    var assembly = Assembly;
                    if (assembly != null) _ = assembly.GetName();
                    _ = other.Name.Length;
                    _ = Id == Guid.Empty;
                    _ = nameof(Version);
                    Func<string> later = () => Name.ToLowerInvariant();
                    Read(self);
                }

                private static void Read(PlugIn source) => _ = {|TRH0114:source.Assembly|}.GetName();
            }
            """);

    [Theory]
    [InlineData("Entry", "public sealed class {|TRH0115:Extension|} : PlugIn { private Extension() {} }")]
    [InlineData("Entry", "public sealed class {|TRH0115:Extension|} : PlugIn; public sealed class Other : PlugIn;")]
    [InlineData("Entry", "public static class Owner { public sealed class Extension : PlugIn; }")]
    [InlineData("Body", "internal static class Application;")]
    [InlineData("Grasshopper", "internal static class Application;")]
    public Task DiscoveryAppliesOnlyToTheRhinoEntryAssembly(string role, string declaration)
        => VerifyAsync(new() {
            GlobalConfig = $"""
                is_global = true
                build_property.RhinoPlugInRole = {role}
                build_property.PlugInId = b4886f03-fe5b-4a43-a816-9f002d5d4478
                """,
            TestCode = $$"""
                using Rhino.PlugIns;
                [assembly: System.Runtime.InteropServices.Guid("b4886f03-fe5b-4a43-a816-9f002d5d4478")]
                {{declaration}}
                """,
        });

    [Fact]
    public Task AClassGuidCannotSupplyAnAssemblyIdentity()
        => VerifyAsync(new() {
            GlobalConfig = "is_global = true\nbuild_property.RhinoPlugInRole = Entry",
            TestCode = """
                using Rhino.PlugIns;
                [System.Runtime.InteropServices.Guid("b4886f03-fe5b-4a43-a816-9f002d5d4478")]
                public sealed class {|TRH0115:Extension|} : PlugIn;
                """,
        });
}
