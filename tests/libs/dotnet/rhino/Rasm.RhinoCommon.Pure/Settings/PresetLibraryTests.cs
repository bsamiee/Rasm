using System.Text.Json.Nodes;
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
    private async Task<(PresetLibrary<ValueSet> Library, PresetLocation Shared, DirectoryInfo Folder)> OpenAsync(params Seq<PresetEntry<ValueSet>> stock) {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        PresetLocation shared = new PresetLocation.Shared(FolderPath.From(folder.FullName).ThrowIfFail());
        PresetLibrary<ValueSet> library = new("looks", ValueSetContext.Default.ValueSet, new StateReading<Seq<PresetLocation>>(IO.pure(Seq(shared)), Source.empty<Unit>()),
            IO.pure(Instant.FromUnixTimeSeconds(0))) { Stock = stock };
        return (library, shared, folder);
    }

    // --- [NAMES]

    [Theory]
    [InlineData(".")]
    [InlineData("..")]
    [InlineData("bad/name")]
    [InlineData("bad:name")]
    [InlineData("bad*name")]
    [InlineData("line\nbreak")]
    public async Task ANameNoFileCouldHoldIsKeptAsWritten(string raw) {
        CancellationToken token = TestContext.Current.CancellationToken;
        (PresetLibrary<ValueSet> library, PresetLocation shared, _) = await OpenAsync();
        await library.Add(None, $" {raw} ", shared, ValueSet.Fields("gain", 3)).RunAsync(token);
        Assert.Equal(raw, Assert.Single(await library.Of(None).Read.RunAsync(token)).Name);
    }

    [Theory]
    [InlineData("")]
    [InlineData(" ")]
    public async Task ABlankNameIsRefusedAndStoresNothing(string raw) {
        (PresetLibrary<ValueSet> library, PresetLocation shared, _) = await OpenAsync();
        await Expect.FailReasonAsync(library.Add(None, raw, shared, ValueSet.Fields("gain", 3)), RhinoReason.Unqualified);
        Assert.Empty(await library.Of(None).Read.RunAsync(TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task ARenameOntoAnotherPresetOfItsFolderChangesNeither() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (PresetLibrary<ValueSet> library, PresetLocation shared, _) = await OpenAsync();
        await library.Add(None, "Proof", shared, ValueSet.Fields("gain", 1)).RunAsync(token);
        PresetEntry<ValueSet> draft = await library.Add(None, "Draft", shared, ValueSet.Fields("gain", 3)).RunAsync(token);
        PresetEntry<ValueSet> edited = await library.Save(None, draft with { Value = ValueSet.Fields("gain", 17) }).RunAsync(token);
        await Expect.FailReasonAsync(library.Save(None, edited with { Name = "Proof" }), RhinoReason.Taken);
        Assert.Equal(Seq(("Draft", ValueSet.Fields("gain", 17)), ("Proof", ValueSet.Fields("gain", 1))),
            (await library.Of(None).Read.RunAsync(token)).Map(static row => (row.Name, row.Value.ThrowIfFail())));
    }

    // --- [STORAGE]

    [Fact]
    public async Task ACorruptPresetKeepsItsOwnFailureWithoutHidingTheStockPreset() {
        CancellationToken token = TestContext.Current.CancellationToken;
        PresetEntry<ValueSet> stock = new(Guid.NewGuid(), "Proof", ValueSet.Fields("gain", 7));
        (PresetLibrary<ValueSet> library, PresetLocation shared, DirectoryInfo folder) = await OpenAsync(stock);
        PresetEntry<ValueSet> saved = await library.Add(None, "Draft", shared, ValueSet.Fields("gain", 2)).RunAsync(token);
        await File.WriteAllTextAsync(Assert.Single(folder.EnumerateFiles("*.json", SearchOption.AllDirectories)).FullName, "{", token);

        Seq<PresetEntry<ValueSet>> listed = await library.Of(None).Read.RunAsync(token);
        Expect.FailedReason(Assert.Single(listed, row => row.Id == saved.Id).Value, StorageReason.Unreadable);
        Assert.Equal(stock.Value, Assert.Single(listed, row => row.Id == stock.Id).Value);
    }

    [Fact]
    public async Task APresetOfTwoVersionsAgoReadsAfterEveryStepAndIsKeptInTheNewestForm() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (PresetLibrary<ValueSet> first, PresetLocation shared, _) = await OpenAsync();
        await first.Add(None, "Proof", shared, ValueSet.Fields("gain", 2)).RunAsync(token);
        PresetLibrary<ValueSet> third = new("looks", ValueSetContext.Default.ValueSet, new StateReading<Seq<PresetLocation>>(IO.pure(Seq(shared)), Source.empty<Unit>()),
            IO.pure(Instant.FromUnixTimeSeconds(1))) {
            Migrations = [static node => new JsonObject { ["exposure"] = node["gain"]!.DeepClone() }, static node => new JsonObject { ["exposure"] = node["exposure"]!.GetValue<int>() * 10 }],
        };

        PresetEntry<ValueSet> read = Assert.Single(await third.Of(None).Read.RunAsync(token));
        Assert.Equal(ValueSet.Fields("exposure", 20), read.Value.ThrowIfFail());
        await third.Save(None, read with { Name = "Night" }).RunAsync(token);

        Assert.Equal(ValueSet.Fields("exposure", 20), Assert.Single(await third.Of(None).Read.RunAsync(token)).Value.ThrowIfFail());
        Expect.FailedReason(Assert.Single(await first.Of(None).Read.RunAsync(token)).Value, RhinoReason.Unreadable);
    }

    [Fact]
    public async Task AStaleRenameNeitherMovesTheNewerValueNorPublishesTheStaleOne() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (PresetLibrary<ValueSet> library, PresetLocation shared, _) = await OpenAsync();
        PresetEntry<ValueSet> stale = await library.Add(None, "Proof", shared, ValueSet.Fields("gain", 2)).RunAsync(token);
        await library.Save(None, stale with { Value = ValueSet.Fields("gain", 17) }).RunAsync(token);

        await Expect.FailReasonAsync(library.Save(None, stale with { Name = "Draft" }), StorageReason.Conflict);

        PresetEntry<ValueSet> kept = Assert.Single(await library.Of(None).Read.RunAsync(token));
        Assert.Equal(("Proof", ValueSet.Fields("gain", 17)), (kept.Name, kept.Value.ThrowIfFail()));
    }

    [Fact(Timeout = 30_000)]
    public async Task CompetingAddsGiveOneWriterTheNameAndPreserveItsValues() {
        (PresetLibrary<ValueSet> library, PresetLocation shared, _) = await OpenAsync();
        Fin<PresetEntry<ValueSet>>[] results = await Fixtures.TogetherAsync(
            () => Expect.RunSafeAsync(library.Add(None, "Night", shared, ValueSet.Fields("gain", 3))),
            () => Expect.RunSafeAsync(library.Add(None, "Night", shared, ValueSet.Fields("gain", 19))));
        PresetEntry<ValueSet> saved = Assert.Single(results, static result => result.IsSucc).ThrowIfFail();
        Error refused = Assert.Single(results, static result => result.IsFail).RequireFailure();
        Assert.True(RhinoReason.Taken.IsCauseOf(refused) || StorageReason.Contended.IsCauseOf(refused), refused.Message);
        PresetEntry<ValueSet> kept = Assert.Single(await library.Of(None).Read.RunAsync(TestContext.Current.CancellationToken));
        Assert.Equal((saved.Id, ValueSet.Fields("gain", results[0].IsSucc ? 3 : 19)), (kept.Id, kept.Value.ThrowIfFail()));
    }

    // --- [SELECTION]

    [Fact]
    public async Task SteppingBackwardFromStockAppliesTheImportedPresetWithoutItsLockedFields() {
        CancellationToken token = TestContext.Current.CancellationToken;
        Guid camera = Guid.NewGuid();
        PresetEntry<ValueSet> stock = new(Guid.NewGuid(), "Day", ValueSet.Fields("gain", 3));
        (PresetLibrary<ValueSet> library, PresetLocation shared, _) = await OpenAsync(stock);
        string path = await fixtures.PathAsync("Night.json");
        await File.WriteAllTextAsync(path, """{"gain":9,"iso":400}""", token);
        await library.Import(None, FilePath.From(path).ThrowIfFail(), shared).RunAsync(token);

        PresetEntry<ValueSet> stepped = Assert.Single(PresetEntry.Stepped(await library.Of(None).Read.RunAsync(token), Some(stock.Id), steps: -1).ToSeq());
        Assert.Equal("Night", stepped.Name);
        Assert.Equal(HashMap((new EntryKey("gain", [], camera), "9")),
            stepped.Value.ThrowIfFail().Over(ValueSet.Fields("gain", 3, target: camera), HashSet(new EntryKey("iso", []))).Entries);
    }
}
