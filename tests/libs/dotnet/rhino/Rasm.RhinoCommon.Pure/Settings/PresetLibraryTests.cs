using System.Text.Json;
using NodaTime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Settings;
using Rasm.Skia.Editing;
using Rasm.Storage.Files;
using Rasm.Testing;
using Xunit;

[assembly: AssemblyFixture(typeof(Fixtures))]

namespace Rasm.RhinoCommon.Pure.Tests.Settings;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PresetLibraryTests(Fixtures fixtures) {
    private static PresetLibrary<ValueSet> Library(params Seq<PresetLocation<ValueSet>> locations)
        => new("looks", ValueSetContext.Default.ValueSet, new StateReading<Seq<PresetLocation<ValueSet>>>(IO.pure(locations), Source.empty<Unit>()),
            IO.pure(Instant.FromUnixTimeSeconds(0)));

    private static PresetName Named(string name) => PresetName.Validated(name).ThrowIfFail();

    private async Task<(DirectoryInfo Folder, PresetLocation<ValueSet> Shared)> SharedAsync() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        return (folder, new PresetLocation<ValueSet>.Shared(FolderPath.From(folder.FullName).ThrowIfFail()));
    }

    private static string Stored(DirectoryInfo folder) => Assert.Single(folder.EnumerateFiles("*.json", SearchOption.AllDirectories)).FullName;

    private static async Task<int> GainAsync(DirectoryInfo folder, CancellationToken token) {
        using JsonDocument reopened = JsonDocument.Parse(await File.ReadAllBytesAsync(Stored(folder), token));
        return reopened.RootElement.GetProperty("Value").GetProperty("gain").GetInt32();
    }

    // --- [NAMES]

    [Theory]
    [InlineData("")]
    [InlineData(" ")]
    public void ABlankNameIsRefused(string raw) => Expect.FailedReason(PresetName.Validated(raw), RhinoReason.Unqualified);

    [Fact]
    public async Task ANameNoFileCouldHoldIsKeptAsWritten() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (_, PresetLocation<ValueSet> shared) = await SharedAsync();
        PresetLibrary<ValueSet> library = Library(shared);
        await library.Add(None, Named(" Dusk 1/2 "), shared, ValueSet.Fields("gain", 3)).RunAsync(token);
        Preset<ValueSet> listed = Assert.Single(await library.Of(None).Read.RunAsync(token));
        Assert.Equal("Dusk 1/2", (string)listed.Name);
    }

    [Fact]
    public async Task ARenameOntoAnotherPresetOfItsFolderChangesNeither() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (_, PresetLocation<ValueSet> shared) = await SharedAsync();
        PresetLibrary<ValueSet> library = Library(shared);
        await library.Add(None, Named("Proof"), shared, ValueSet.Fields("gain", 1)).RunAsync(token);
        Preset<ValueSet> draft = await library.Add(None, Named("Draft"), shared, ValueSet.Fields("gain", 17)).RunAsync(token);
        await Expect.FailReasonAsync(library.Save(None, draft with { Name = Named("Proof") }), RhinoReason.Taken);
        Seq<Preset<ValueSet>> listed = await library.Of(None).Read.RunAsync(token);
        Assert.Equal(["Draft", "Proof"], listed.Map(static row => (string)row.Name).Order(StringComparer.Ordinal));
    }

    // --- [STORAGE]

    [Fact]
    public async Task ACorruptPresetKeepsItsOwnFailureWithoutHidingTheStockPreset() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (DirectoryInfo folder, PresetLocation<ValueSet> shared) = await SharedAsync();
        Preset<ValueSet> stock = new(Guid.NewGuid(), Named("Proof"), ValueSet.Fields("gain", 7));
        PresetLibrary<ValueSet> library = Library(shared, new PresetLocation<ValueSet>.Stock([stock]));
        Preset<ValueSet> saved = await library.Add(None, Named("Draft"), shared, ValueSet.Fields("gain", 2)).RunAsync(token);
        await File.WriteAllTextAsync(Stored(folder), "{", token);

        Seq<Preset<ValueSet>> listed = await library.Of(None).Read.RunAsync(token);
        Expect.FailedReason(Assert.Single(listed, row => row.Id == saved.Id).Value, StorageReason.Unreadable);
        Assert.Equal(stock.Value, Assert.Single(listed, row => row.Id == stock.Id).Value);
    }

    [Fact]
    public async Task AStaleRenameNeitherMovesTheNewerValueNorPublishesTheStaleOne() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (DirectoryInfo folder, PresetLocation<ValueSet> shared) = await SharedAsync();
        PresetLibrary<ValueSet> library = Library(shared);
        Preset<ValueSet> stale = await library.Add(None, Named("Proof"), shared, ValueSet.Fields("gain", 2)).RunAsync(token);
        await library.Save(None, stale with { Value = ValueSet.Fields("gain", 17) }).RunAsync(token);

        await Expect.FailReasonAsync(library.Save(None, stale with { Name = Named("Draft") }), StorageReason.Conflict);

        Assert.Equal("Proof", (string)Assert.Single(await library.Of(None).Read.RunAsync(token)).Name);
        Assert.Equal(17, await GainAsync(folder, token));
    }

    [Fact(Timeout = 30_000)]
    public async Task CompetingAddsGiveOneWriterTheNameAndPreserveItsValues() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (DirectoryInfo folder, PresetLocation<ValueSet> shared) = await SharedAsync();
        PresetLibrary<ValueSet> library = Library(shared);
        Fin<Preset<ValueSet>>[] results = await Fixtures.TogetherAsync(
            () => Expect.RunSafeAsync(library.Add(None, Named("Night"), shared, ValueSet.Fields("gain", 3))),
            () => Expect.RunSafeAsync(library.Add(None, Named("Night"), shared, ValueSet.Fields("gain", 19))));
        Assert.Single(results, static result => result.IsFail);
        Assert.Equal(results[0].IsSucc ? 3 : 19, await GainAsync(folder, token));
    }

    [Fact]
    public async Task AFileHoldingTheValueAloneIsImportedUnderItsFileName() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (_, PresetLocation<ValueSet> shared) = await SharedAsync();
        string path = await fixtures.PathAsync("Night.json");
        await File.WriteAllTextAsync(path, JsonSerializer.Serialize(new { gain = 9, iso = 400 }), token);
        Preset<ValueSet> added = await Library(shared).Import(None, FilePath.From(path).ThrowIfFail(), shared).RunAsync(token);
        Assert.Equal("Night", (string)added.Name);
        Assert.Equal(HashMap((new EntryKey("gain", []), "9"), (new EntryKey("iso", []), "400")), added.Value.ThrowIfFail().Entries);
    }

    // --- [SELECTION]

    [Fact]
    public void ASharedPresetMustMatchEveryUnlockedCamera() {
        Guid dim = Guid.NewGuid();
        Guid bright = Guid.NewGuid();
        ValueSet selected = new(HashMap((new EntryKey("gain", [], dim), "2"), (new EntryKey("gain", [], bright), "7")));
        ValueSet preset = ValueSet.Fields("gain", 2);
        Assert.False(preset.Matches(selected, []));
        Assert.True(preset.Matches(selected, HashSet(new EntryKey("gain", [], bright))));
        Assert.False(preset.Matches(selected, HashSet(new EntryKey("gain", []))));
    }

    [Fact]
    public void AMatchingPresetNeedsAtLeastOneUnlockedFieldInCommon() {
        EntryKey iso = new("iso", []);
        EntryKey gain = new("gain", []);
        ValueSet current = new(HashMap((iso, "400"), (gain, "2")));
        ValueSet preset = new(HashMap((iso, "800"), (gain, "2"), (new EntryKey("unknown", []), "1")));
        Assert.True(preset.Matches(current, HashSet(iso)));
        Assert.False(preset.Matches(current, HashSet(gain)));
        Assert.False(preset.Matches(current, HashSet(iso, gain)));
    }
}
