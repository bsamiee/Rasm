using System.Reflection;
using System.Reflection.Emit;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rhino.PlugIns;
using Xunit;

namespace Rasm.RhinoCommon.Tests.PlugIns;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class InstalledPlugInsTests {

    // --- [CATALOG]

    [Fact]
    public Task LoadedAndUnloadedFiltersPartitionTheHostCatalogWithoutDroppingOrDuplicatingAPlugIn()
        => RhinoHost.RunAsync((
            from installed in IO.lift(static () => PlugIn.GetInstalledPlugIns(localizedPlugInName: false).Keys
                .Select(PlugIn.GetPlugInInfo).Where(static row => row is not null && row.PlugInType is not PlugInType.None)
                .Select(static row => (row.Id, row.IsLoaded)).ToArray())
            from loaded in InstalledPlugIns.Find(loaded: true)
            from dormant in InstalledPlugIns.Find(loaded: false)
            select (installed, loaded, dormant)).Map(static catalog => {
                Assert.NotEmpty(catalog.installed);
                Assert.Equal(catalog.installed.OrderBy(static row => row.Id),
                    catalog.loaded.Map(static row => (row.Id, true)).Concat(catalog.dormant.Map(static row => (row.Id, false))).OrderBy(static row => row.Id));
                return unit;
            }).OnMainThread);

    // --- [IDENTITIES]

    [Fact]
    public void AssemblyWithoutAGuidDeclarationHasNoIdentity() {
        Assembly undeclared = AssemblyBuilder.DefineDynamicAssembly(new AssemblyName("NoIdentity"), AssemblyBuilderAccess.RunAndCollect);
        Expect.FailedReason(InstalledPlugIns.Identity(undeclared), RhinoReason.Missing);
    }

    [Fact]
    public void MalformedDeclaredGuidIsAnInvalidIdentityRatherThanAMissingOne() {
        ConstructorInfo? constructor = typeof(GuidAttribute).GetConstructor([typeof(string)]);
        Assert.NotNull(constructor);
        PersistedAssemblyBuilder assembly = new(new AssemblyName("InvalidIdentity"), typeof(object).Assembly, [new CustomAttributeBuilder(constructor, ["not-a-guid"])]);
        _ = assembly.DefineDynamicModule(nameof(InstalledPlugInsTests));
        using MemoryStream image = new();
        assembly.Save(image);
        Expect.FailedReason(InstalledPlugIns.Identity(Assembly.Load(image.ToArray())), RhinoReason.Invalid);
    }

    // --- [LOADING]

    [Fact]
    public async Task UnknownPlugInCannotBeLoadedOrHaveItsProtectionChanged() {
        Guid unknown = Guid.NewGuid();
        await Expect.FailReasonAsync(InstalledPlugIns.Load(unknown), RhinoReason.Missing);
        await Expect.FailReasonAsync(InstalledPlugIns.LoadsSilently(unknown).Write(value: true), RhinoReason.Missing);
    }

    [Fact]
    public async Task LoadedPlugInRejectsAChangeOfLoadProtectionButAcceptsTheExistingSetting() {
        (Guid id, bool silent) = await RhinoHost.RunAsync(InstalledPlugIns.Find(loaded: true).Map(static rows => {
            PlugInInfo loaded = rows[0];
            Assert.True(loaded.IsLoadProtected(out bool silent));
            return (loaded.Id, silent);
        }).OnMainThread);

        await RhinoHost.RunAsync(InstalledPlugIns.LoadsSilently(id).Write(silent));
        await Expect.FailReasonAsync(InstalledPlugIns.LoadsSilently(id).Write(!silent), RhinoReason.Unavailable);

        Assert.Equal((true, silent), await RhinoHost.RunAsync(IO.lift(() => {
            PlugInInfo actual = Assert.IsType<PlugInInfo>(PlugIn.GetPlugInInfo(id));
            return (actual.IsLoadProtected(out bool retained) && actual.IsLoaded, retained);
        }).OnMainThread));
    }
}
