using NodaTime;
using Rasm.Editing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Settings;
using Rasm.Storage.Files;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Settings;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PresetLibraryTests(Fixtures fixtures) {
    private async Task<(PresetLibrary<ValueSet> Library, PresetLocation Shared, DirectoryInfo Folder)> OpenAsync(params Seq<Preset<ValueSet>> stock) {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        PresetLocation shared = new PresetLocation.Shared(FolderPath.From(folder.FullName).ThrowIfFail());
        PresetLibrary<ValueSet> library = new("looks", ValueSetContext.Default.ValueSet, new StateReading<Seq<PresetLocation>>(IO.pure(Seq(shared)), Source.empty<Unit>()),
            IO.pure(Instant.FromUnixTimeSeconds(0))) { Stock = stock };
        return (library, shared, folder);
    }

    // --- [NAMES]

    [Fact]
    public async Task ANameNoFileCouldHoldIsKeptAsWrittenAndABlankOneIsRefused() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (PresetLibrary<ValueSet> library, PresetLocation shared, _) = await OpenAsync();
        await library.Add(None, " Dusk 1/2 ", shared, ValueSet.Fields("gain", 3)).RunAsync(token);
        await Expect.FailReasonAsync(library.Add(None, " ", shared, ValueSet.Fields("gain", 3)), RhinoReason.Unqualified);
        Assert.Equal("Dusk 1/2", Assert.Single(await library.Of(None).Read.RunAsync(token)).Name);
    }

    [Fact]
    public async Task ARenameOntoAnotherPresetOfItsFolderChangesNeither() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (PresetLibrary<ValueSet> library, PresetLocation shared, _) = await OpenAsync();
        await library.Add(None, "Proof", shared, ValueSet.Fields("gain", 1)).RunAsync(token);
        Preset<ValueSet> draft = await library.Add(None, "Draft", shared, ValueSet.Fields("gain", 17)).RunAsync(token);
        await Expect.FailReasonAsync(library.Save(None, draft with { Name = "Proof" }), RhinoReason.Taken);
        Seq<Preset<ValueSet>> listed = await library.Of(None).Read.RunAsync(token);
        Assert.Equal(["Draft", "Proof"], listed.Map(static row => row.Name));
    }

    // --- [STORAGE]

    [Fact]
    public async Task ACorruptPresetKeepsItsOwnFailureWithoutHidingTheStockPreset() {
        CancellationToken token = TestContext.Current.CancellationToken;
        Preset<ValueSet> stock = new(Guid.NewGuid(), "Proof", ValueSet.Fields("gain", 7));
        (PresetLibrary<ValueSet> library, PresetLocation shared, DirectoryInfo folder) = await OpenAsync(stock);
        Preset<ValueSet> saved = await library.Add(None, "Draft", shared, ValueSet.Fields("gain", 2)).RunAsync(token);
        await File.WriteAllTextAsync(Assert.Single(folder.EnumerateFiles("*.json", SearchOption.AllDirectories)).FullName, "{", token);

        Seq<Preset<ValueSet>> listed = await library.Of(None).Read.RunAsync(token);
        Expect.FailedReason(Assert.Single(listed, row => row.Id == saved.Id).Value, StorageReason.Unreadable);
        Assert.Equal(stock.Value, Assert.Single(listed, row => row.Id == stock.Id).Value);
    }

    [Fact]
    public async Task AStaleRenameNeitherMovesTheNewerValueNorPublishesTheStaleOne() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (PresetLibrary<ValueSet> library, PresetLocation shared, _) = await OpenAsync();
        Preset<ValueSet> stale = await library.Add(None, "Proof", shared, ValueSet.Fields("gain", 2)).RunAsync(token);
        await library.Save(None, stale with { Value = ValueSet.Fields("gain", 17) }).RunAsync(token);

        await Expect.FailReasonAsync(library.Save(None, stale with { Name = "Draft" }), StorageReason.Conflict);

        Preset<ValueSet> kept = Assert.Single(await library.Of(None).Read.RunAsync(token));
        Assert.Equal(("Proof", ValueSet.Fields("gain", 17)), (kept.Name, kept.Value.ThrowIfFail()));
    }

    [Fact(Timeout = 30_000)]
    public async Task CompetingAddsGiveOneWriterTheNameAndPreserveItsValues() {
        (PresetLibrary<ValueSet> library, PresetLocation shared, _) = await OpenAsync();
        Fin<Preset<ValueSet>>[] results = await Fixtures.TogetherAsync(
            () => Expect.RunSafeAsync(library.Add(None, "Night", shared, ValueSet.Fields("gain", 3))),
            () => Expect.RunSafeAsync(library.Add(None, "Night", shared, ValueSet.Fields("gain", 19))));
        Preset<ValueSet> kept = Assert.Single(await library.Of(None).Read.RunAsync(TestContext.Current.CancellationToken));
        Assert.Equal(Assert.Single(results, static result => result.IsSucc).ThrowIfFail().Value.ThrowIfFail(), kept.Value.ThrowIfFail());
    }

    [Fact]
    public async Task AFileHoldingTheValueAloneIsImportedUnderItsFileName() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (PresetLibrary<ValueSet> library, PresetLocation shared, _) = await OpenAsync();
        string path = await fixtures.PathAsync("Night.json");
        await File.WriteAllTextAsync(path, """{"gain":9,"iso":400}""", token);
        Preset<ValueSet> added = await library.Import(None, FilePath.From(path).ThrowIfFail(), shared).RunAsync(token);
        Assert.Equal("Night", added.Name);
        Assert.Equal(HashMap((new EntryKey("gain", []), "9"), (new EntryKey("iso", []), "400")), added.Value.ThrowIfFail().Entries);
    }
}
