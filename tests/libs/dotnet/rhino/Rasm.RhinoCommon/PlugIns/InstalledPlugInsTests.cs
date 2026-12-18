using System.Reflection;
using System.Reflection.Emit;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
#if !WINDOWS
using Rhino;
#endif
using Rhino.PlugIns;
using Xunit;

namespace Rasm.RhinoCommon.Tests.PlugIns;

public sealed class InstalledPlugInsTests {
#if !WINDOWS
    [Fact]
    public async Task TheMacSchemeListIncludesTheActiveSchemeOrReportsEnumerationUnavailable() {
        string current = await RhinoHost.RunAsync(IO.lift(static () => RhinoApp.SchemeName).OnMainThread);
        Fin<Seq<Scheme>> installed = await RhinoHost.RunSafeAsync(Scheme.Installed.OnMainThread);
        Scheme active = string.IsNullOrWhiteSpace(current) ? Scheme.Default : Scheme.Create(current);

        Assert.True(
            installed.Match(
                Succ: rows => rows.Exists(row => row == active),
                Fail: error => error.Single<Fault<RhinoReason>>().Reason == Some(RhinoReason.Unavailable)),
            installed.ToString());
    }
#endif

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

    [Fact]
    public async Task UnknownPlugInCannotBeLoadedOrHaveItsProtectionChanged() {
        Guid unknown = Guid.NewGuid();
        Assert.Null(await RhinoHost.RunAsync(IO.lift(() => PlugIn.GetPlugInInfo(unknown)).OnMainThread));
        await Expect.FailReasonAsync(InstalledPlugIns.Load(unknown, new LoadOptions()).OnMainThread, RhinoReason.Missing);
        await Expect.FailReasonAsync(InstalledPlugIns.LoadsSilently(unknown).Write(value: true).OnMainThread, RhinoReason.Missing);
    }

    [Fact]
    public Task LoadedAndUnloadedFiltersPartitionTheHostCatalogWithoutDroppingOrDuplicatingAPlugIn()
        => RhinoHost.RunAsync((
            from installed in IO.lift(static () => PlugIn.GetInstalledPlugIns(localizedPlugInName: false).Keys
                .Select(PlugIn.GetPlugInInfo).Where(static row => row is not null && row.PlugInType is not PlugInType.None)
                .Select(static row => (row.Id, row.IsLoaded)).ToArray())
            from loaded in InstalledPlugIns.Find(new PlugInFilter { Unloaded = false })
            from dormant in InstalledPlugIns.Find(new PlugInFilter { Loaded = false })
            from compared in IO.lift(() => {
                Assert.NotEmpty(installed);
                Assert.Equal(installed.OrderBy(static row => row.Id),
                    loaded.Map(static row => (row.Id, true)).Concat(dormant.Map(static row => (row.Id, false))).OrderBy(static row => row.Id));
            })
            select unit).OnMainThread);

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
