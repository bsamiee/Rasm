using System.Reflection;
using System.Reflection.Emit;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Settings;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.PlugIns;
using Xunit;

namespace Rasm.RhinoCommon.Tests.PlugIns;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class InstalledPlugInsTests {

    // --- [CATALOG]

    [Fact]
    public async Task InstalledSchemesListEachStoredSchemeAndTheActiveSchemeOnce() {
        string name = $"{nameof(InstalledPlugInsTests)}-{Guid.NewGuid():N}";
        Scheme stored = Scheme.Create(name.ToUpperInvariant());
        (Seq<Scheme> installed, Scheme active) = await RhinoHost.RunAsync((
            from folder in IO.lift(static () => Directory.CreateDirectory(Path.Join(FileSettings.GetDataFolder(currentUser: true), "settings")))
            from written in use(IO.lift(() => {
                string path = Path.Join(folder.FullName, $"settings-sCheme__{name}.xml");
                using StreamWriter writer = new(File.Open(path, FileMode.CreateNew, FileAccess.Write));
                writer.Write("<settings />");
                return path;
            }), static path => IO.lift(() => File.Delete(path)))
            from rows in Scheme.Installed
            select (rows, Scheme.TryCreate(RhinoApp.SchemeName, out Scheme? current) ? current : Scheme.Default)).Bracket().OnMainThread);

        Assert.Single(installed, scheme => scheme == stored);
        Assert.Single(installed, scheme => scheme == active);
    }

    [Fact]
    public Task LoadedAndUnloadedFiltersPartitionTheHostCatalogWithoutDroppingOrDuplicatingAPlugIn()
        => RhinoHost.RunAsync((
            from installed in IO.lift(static () => PlugIn.GetInstalledPlugIns(localizedPlugInName: false).Keys
                .Select(PlugIn.GetPlugInInfo).Where(static row => row is not null && row.PlugInType is not PlugInType.None)
                .Select(static row => (row.Id, row.IsLoaded)).ToArray())
            from loaded in InstalledPlugIns.Find(new PlugInFilter { Unloaded = false })
            from dormant in InstalledPlugIns.Find(new PlugInFilter { Loaded = false })
            select (installed, loaded, dormant)).Map(static catalog => {
                Assert.NotEmpty(catalog.installed);
                Assert.Equal(catalog.installed.OrderBy(static row => row.Id),
                    catalog.loaded.Map(static row => (row.Id, true)).Concat(catalog.dormant.Map(static row => (row.Id, false))).OrderBy(static row => row.Id));
                return unit;
            }).OnMainThread);

    // --- [IDENTITIES]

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

    // --- [LOADING]

    [Fact]
    public async Task UnknownPlugInCannotBeLoadedOrHaveItsProtectionChanged() {
        Guid unknown = Guid.NewGuid();
        await Expect.FailReasonAsync(InstalledPlugIns.Load(unknown, new LoadOptions()).OnMainThread, RhinoReason.Missing);
        await Expect.FailReasonAsync(InstalledPlugIns.LoadsSilently(unknown).Write(value: true).OnMainThread, RhinoReason.Missing);
    }

    [Fact]
    public async Task LoadedPlugInRejectsAChangeOfLoadProtectionButAcceptsTheExistingSetting() {
        (Guid id, bool silent) = await RhinoHost.RunAsync(InstalledPlugIns.Find(new()).Map(static rows => {
            PlugInInfo loaded = rows.First(static row => row.IsLoaded);
            Assert.True(loaded.IsLoadProtected(out bool silent));
            return (loaded.Id, silent);
        }).OnMainThread);

        await RhinoHost.RunAsync(InstalledPlugIns.LoadsSilently(id).Write(silent).OnMainThread);
        await Expect.FailReasonAsync(InstalledPlugIns.LoadsSilently(id).Write(!silent).OnMainThread, RhinoReason.Unavailable);

        Assert.Equal((true, silent), await RhinoHost.RunAsync(IO.lift(() => {
            PlugInInfo actual = Assert.IsType<PlugInInfo>(PlugIn.GetPlugInInfo(id));
            return (actual.IsLoadProtected(out bool retained) && actual.IsLoaded, retained);
        }).OnMainThread));
    }
}
