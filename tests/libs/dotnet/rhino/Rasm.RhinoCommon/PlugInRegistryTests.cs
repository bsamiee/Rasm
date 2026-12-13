using System.Reflection;
using System.Reflection.Emit;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.PlugIns;
using Rhino.PlugIns;
using Xunit;

namespace Rasm.RhinoCommon.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PlugInRegistryTests {

    // --- [IDENTITY]

    [Fact]
    public void DeclaredAssemblyGuidIsThePlugInIdentity() {
        Assembly assembly = typeof(PlugInRegistryTests).Assembly;
        GuidAttribute declaration = Assert.IsType<GuidAttribute>(assembly.GetCustomAttribute<GuidAttribute>());
        Assert.Equal(Guid.Parse(declaration.Value), PlugInRegistry.Identity(assembly).ThrowIfFail());
    }

    [Fact]
    public void AssemblyWithoutAGuidDeclarationHasNoIdentity()
        => Expect.FailedReason(PlugInRegistry.Identity(AssemblyBuilder.DefineDynamicAssembly(new AssemblyName("NoIdentity"), AssemblyBuilderAccess.RunAndCollect)), RhinoReason.Missing);

    [Fact]
    public void MalformedDeclaredGuidIsAnInvalidIdentityRatherThanAMissingOne() {
        ConstructorInfo? constructor = typeof(GuidAttribute).GetConstructor([typeof(string)]);
        Assert.NotNull(constructor);
        PersistedAssemblyBuilder assembly = new(new AssemblyName("InvalidIdentity"), typeof(object).Assembly, [new CustomAttributeBuilder(constructor, ["not-a-guid"])]);
        _ = assembly.DefineDynamicModule(nameof(PlugInRegistryTests));
        using MemoryStream image = new();
        assembly.Save(image);
        Expect.FailedReason(PlugInRegistry.Identity(Assembly.Load(image.ToArray())), RhinoReason.Invalid);
    }

    // --- [REGISTRY]

    [Fact]
    public async Task UnknownPlugInCannotBeLoadedOrHaveItsProtectionChanged() {
        Guid unknown = Guid.NewGuid();
        Assert.Null(await RhinoHost.RunAsync(IO.lift(() => PlugIn.GetPlugInInfo(unknown)).OnUiThread()));
        await Expect.FailReasonAsync(PlugInRegistry.LoadPlugIns([unknown]).OnUiThread(), RhinoReason.Missing);
        await Expect.FailReasonAsync(PlugInRegistry.SetLoadProtection(unknown, loadSilently: true).OnUiThread(), RhinoReason.Missing);
    }

    [Fact]
    public async Task LoadedPlugInRejectsAChangeOfLoadProtectionButAcceptsTheExistingSetting() {
        (Guid id, bool silent) = await RhinoHost.RunAsync(PlugInRegistry.InstalledPlugIns.Map(static rows => {
            PlugInInfo loaded = rows.First(static row => row.IsLoaded);
            loaded.IsLoadProtected(out bool silent);
            return (loaded.Id, silent);
        }).OnUiThread());

        await RhinoHost.RunAsync(PlugInRegistry.SetLoadProtection(id, silent).OnUiThread());
        await Expect.FailReasonAsync(PlugInRegistry.SetLoadProtection(id, !silent).OnUiThread(), RhinoReason.Unavailable);

        Assert.Equal((true, silent), await RhinoHost.RunAsync(IO.lift(() => {
            PlugInInfo actual = PlugIn.GetPlugInInfo(id);
            actual.IsLoadProtected(out bool retained);
            return (actual.IsLoaded, retained);
        }).OnUiThread()));
    }
}
