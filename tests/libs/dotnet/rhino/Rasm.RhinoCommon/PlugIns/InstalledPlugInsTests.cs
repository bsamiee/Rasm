using System.Reflection;
using System.Reflection.Emit;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rhino.PlugIns;
using Xunit;

namespace Rasm.RhinoCommon.Tests.PlugIns;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class InstalledPlugInsTests {

    // --- [IDENTITY]

    [Fact]
    public void DeclaredAssemblyGuidIsThePlugInIdentity() {
        Assembly assembly = typeof(InstalledPlugInsTests).Assembly;
        GuidAttribute declaration = Assert.IsType<GuidAttribute>(assembly.GetCustomAttribute<GuidAttribute>());
        Assert.Equal(Guid.Parse(declaration.Value), InstalledPlugIns.Identity(new PlugInReference.Declared(assembly)).ThrowIfFail());
    }

    [Fact]
    public void AssemblyWithoutAGuidDeclarationHasNoIdentity()
        => Expect.FailedReason(
            InstalledPlugIns.Identity(new PlugInReference.Declared(AssemblyBuilder.DefineDynamicAssembly(new AssemblyName("NoIdentity"), AssemblyBuilderAccess.RunAndCollect))),
            RhinoReason.Missing);

    [Fact]
    public void MalformedDeclaredGuidIsAnInvalidIdentityRatherThanAMissingOne() {
        ConstructorInfo? constructor = typeof(GuidAttribute).GetConstructor([typeof(string)]);
        Assert.NotNull(constructor);
        PersistedAssemblyBuilder assembly = new(new AssemblyName("InvalidIdentity"), typeof(object).Assembly, [new CustomAttributeBuilder(constructor, ["not-a-guid"])]);
        _ = assembly.DefineDynamicModule(nameof(InstalledPlugInsTests));
        using MemoryStream image = new();
        assembly.Save(image);
        Expect.FailedReason(InstalledPlugIns.Identity(new PlugInReference.Declared(Assembly.Load(image.ToArray()))), RhinoReason.Invalid);
    }

    // --- [REGISTRY]

    [Fact]
    public async Task UnknownPlugInCannotBeLoadedOrHaveItsProtectionChanged() {
        Guid unknown = Guid.NewGuid();
        Assert.Null(await RhinoHost.RunAsync(IO.lift(() => PlugIn.GetPlugInInfo(unknown)).OnMainThread));
        await Expect.FailReasonAsync(InstalledPlugIns.Load(unknown, new LoadOptions()).OnMainThread, RhinoReason.Missing);
        await Expect.FailReasonAsync(InstalledPlugIns.LoadsSilently(unknown).Write(value: true).OnMainThread, RhinoReason.Missing);
    }

    [Fact]
    public async Task LoadedPlugInRejectsAChangeOfLoadProtectionButAcceptsTheExistingSetting() {
        (Guid id, bool silent) = await RhinoHost.RunAsync(InstalledPlugIns.Find(new()).Map(static rows => {
            PlugInInfo loaded = rows.First(static row => row.IsLoaded);
            loaded.IsLoadProtected(out bool silent);
            return (loaded.Id, silent);
        }).OnMainThread);

        await RhinoHost.RunAsync(InstalledPlugIns.LoadsSilently(id).Write(silent).OnMainThread);
        await Expect.FailReasonAsync(InstalledPlugIns.LoadsSilently(id).Write(!silent).OnMainThread, RhinoReason.Unavailable);

        Assert.Equal((true, silent), await RhinoHost.RunAsync(IO.lift(() => {
            PlugInInfo actual = Assert.IsType<PlugInInfo>(PlugIn.GetPlugInInfo(id));
            actual.IsLoadProtected(out bool retained);
            return (actual.IsLoaded, retained);
        }).OnMainThread));
    }
}
