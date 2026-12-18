using System.Text.Json;
using NodaTime;
using Rasm.Data;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Settings;
using Rasm.Testing;
using Xunit;

[assembly: AssemblyFixture(typeof(Fixtures))]

namespace Rasm.RhinoCommon.Pure.Tests.Settings;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PresetsTests(Fixtures fixtures) {

    // --- [NAMES]

    public static TheoryData<string> UnsafeNames => ["", " ", ".", "..", "bad/name", "bad:name", "bad*name", "line\nbreak"];

    [Theory]
    [MemberData(nameof(UnsafeNames))]
    public void ANameThatWouldChangeOnDiskIsRefused(string raw) => Expect.FailedReason(PresetName.Validated(raw), RhinoReason.Unqualified);

    // --- [STORAGE]

    [Fact]
    public async Task ACorruptPresetKeepsItsOwnFailureWithoutHidingTheCurrentStockPreset() {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        PresetTier.Stored tier = new(new FolderAddress(FolderPath.From(folder.FullName).ThrowIfFail()), "looks");
        ValueSet current = ValueSet.Fields("gain", 7);
        Preset stock = new(PresetName.Validated("Proof").ThrowIfFail(), current);
        PresetBinding binding = new([tier, new PresetTier.Stock([stock])], IO.pure(Instant.FromUnixTimeSeconds(0)),
            IO.pure(current), IO.pure(HashSet<EntryKey>()), static _ => IO.fail<ValueDiff>(Errors.Cancelled));
        Preset saved = await binding.Save(PresetName.Validated("Draft").ThrowIfFail(), tier).RunAsync(token);
        string file = Assert.Single(Directory.EnumerateFiles(Path.Join(folder.FullName, tier.Collection), "*.json"));
        await File.WriteAllTextAsync(file, "{", token);

        PresetShelf shelf = await binding.Shelf.RunAsync(token);
        Preset damaged = Assert.Single(shelf.Listed, row => row.Name == saved.Name);
        Expect.FailedReason(damaged.Values, DataReason.Unreadable);
        Assert.Equal(Some(stock), await binding.Current(shelf).RunAsync(token));
    }

    [Fact]
    public async Task ARenameCollidingWithAStockNameKeepsTheStoredRevision() {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        PresetTier.Stored tier = new(new FolderAddress(FolderPath.From(folder.FullName).ThrowIfFail()), "looks");
        Preset stock = new(PresetName.Validated("Proof").ThrowIfFail(), ValueSet.Fields("gain", 1));
        Atom<int> gain = Atom(3);
        PresetBinding binding = new([new PresetTier.Stock([stock]), tier], IO.pure(Instant.FromUnixTimeSeconds(0)),
            gain.ValueIO.Map(static value => ValueSet.Fields("gain", value)), IO.pure(HashSet<EntryKey>()), static _ => IO.fail<ValueDiff>(Errors.Cancelled));
        Preset saved = await binding.Save(PresetName.Validated(" Draft ").ThrowIfFail(), tier).RunAsync(token);
        _ = gain.Swap(static _ => 17);
        Preset edited = await binding.Replace(saved).RunAsync(token);
        await Expect.FailReasonAsync(binding.Rename(edited, PresetName.Validated(" pROOF ").ThrowIfFail()), RhinoReason.Taken);
        string file = Assert.Single(Directory.EnumerateFiles(Path.Join(folder.FullName, tier.Collection), "*.json"));
        Assert.Equal("Draft.json", Path.GetFileName(file));
        using JsonDocument reopened = JsonDocument.Parse(await File.ReadAllBytesAsync(file, token));
        Assert.Equal(17, reopened.RootElement.GetProperty("gain").GetInt32());
    }

    [Fact]
    public async Task AStaleRenameNeitherMovesTheNewerRevisionNorPublishesTheStaleOne() {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        PresetTier.Stored tier = new(new FolderAddress(FolderPath.From(folder.FullName).ThrowIfFail()), "looks");
        PresetBinding binding = new([tier], IO.pure(Instant.FromUnixTimeSeconds(0)), IO.pure(ValueSet.Fields("gain", 2)),
            IO.pure(HashSet<EntryKey>()), static _ => IO.fail<ValueDiff>(Errors.Cancelled));
        Preset stale = await binding.Save(PresetName.Validated("Proof").ThrowIfFail(), tier).RunAsync(token);
        PresetBinding writer = binding with { Shown = IO.pure(ValueSet.Fields("gain", 17)) };
        await writer.Replace(stale).RunAsync(token);

        await Expect.FailReasonAsync(binding.Rename(stale, PresetName.Validated("Draft").ThrowIfFail()), DataReason.Conflict);

        string retained = Assert.Single(Directory.EnumerateFiles(Path.Join(folder.FullName, tier.Collection), "*.json"));
        Assert.Equal("Proof.json", Path.GetFileName(retained));
        using JsonDocument reopened = JsonDocument.Parse(await File.ReadAllBytesAsync(retained, token));
        Assert.Equal(17, reopened.RootElement.GetProperty("gain").GetInt32());
    }

    [Theory(Timeout = 30_000)]
    [InlineData(false)]
    [InlineData(true)]
    public async Task CompetingSavesGiveOneWriterTheCaseInsensitiveNameAndPreserveItsValues(bool acrossTiers) {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FolderAddress address = new(FolderPath.From(folder.FullName).ThrowIfFail());
        PresetTier.Stored local = new(address, "local");
        PresetTier.Stored contender = acrossTiers ? new(address, "shared") : local;
        PresetBinding binding = new(acrossTiers ? [local, contender] : [local], IO.pure(Instant.FromUnixTimeSeconds(0)), IO.pure(ValueSet.Fields("gain", 3)),
            IO.pure(HashSet<EntryKey>()), static _ => IO.fail<ValueDiff>(Errors.Cancelled));
        PresetBinding other = binding with { Shown = IO.pure(ValueSet.Fields("gain", 19)) };
        Fin<Preset>[] results = await Fixtures.TogetherAsync(
            () => Expect.RunSafeAsync(binding.Save(PresetName.Validated("Night").ThrowIfFail(), local)),
            () => Expect.RunSafeAsync(other.Save(PresetName.Validated("NIGHT").ThrowIfFail(), contender)));

        Preset saved = Assert.Single(results, static result => result.IsSucc).ThrowIfFail();
        Expect.FailedReason(Assert.Single(results, static result => result.IsFail), RhinoReason.Taken);
        string retained = Assert.Single(folder.EnumerateFiles("*.json", SearchOption.AllDirectories)).FullName;
        bool firstWon = results[0].IsSucc;
        Assert.Equal(Some(firstWon ? local : contender), saved.Tier);
        Assert.Equal(Path.Join(folder.FullName, firstWon ? local.Collection : contender.Collection, firstWon ? "Night.json" : "NIGHT.json"), retained);
        using JsonDocument reopened = JsonDocument.Parse(await File.ReadAllBytesAsync(retained, token));
        Assert.Equal(firstWon ? 3 : 19, reopened.RootElement.GetProperty("gain").GetInt32());
    }

    // --- [SELECTION]

    [Fact]
    public async Task SteppingBackwardFromStockAppliesTheImportedPresetWithoutItsLockedFields() {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        PresetTier.Stored tier = new(new FolderAddress(FolderPath.From(folder.FullName).ThrowIfFail()), "looks");
        Guid camera = Guid.NewGuid();
        Preset stock = new(PresetName.Validated("Day").ThrowIfFail(), ValueSet.Fields("gain", 3));
        Atom<Seq<ValueSet>> applied = Atom(Seq<ValueSet>());
        PresetBinding binding = new([new PresetTier.Stock([stock]), tier], IO.pure(Instant.FromUnixTimeSeconds(0)),
            IO.pure(ValueSet.Fields("gain", 3, target: camera)), IO.pure(HashSet(new EntryKey("iso", []))),
            values => applied.SwapIO(held => held.Add(values)).Map(static _ => ValueDiff.Unchanged));
        string path = await fixtures.PathAsync("Night.json");
        FilePath file = FilePath.From(path).ThrowIfFail();
        await File.WriteAllTextAsync(path, JsonSerializer.Serialize(new { gain = 9, iso = 400 }), token);
        await binding.Import(file, tier).RunAsync(token);

        await binding.Stepped(-1).RunAsync(token);
        Assert.Equal(HashMap((new EntryKey("gain", [], camera), "9")), Assert.Single(applied.Value).Entries);
    }

    [Fact]
    public void ASharedPresetMustMatchEveryUnlockedCamera() {
        Guid dim = Guid.NewGuid();
        Guid bright = Guid.NewGuid();
        ValueSet selected = new(HashMap((new EntryKey("gain", [], dim), "2"), (new EntryKey("gain", [], bright), "7")));
        ValueSet preset = ValueSet.Fields("gain", 2);
        Assert.False(PresetShelf.Matches(preset, selected, []));
        Assert.True(PresetShelf.Matches(preset, selected, HashSet(new EntryKey("gain", [], bright))));
        Assert.False(PresetShelf.Matches(preset, selected, HashSet(new EntryKey("gain", []))));
    }

    [Fact]
    public void AMatchingPresetNeedsAtLeastOneUnlockedFieldInCommon() {
        EntryKey iso = new("iso", []);
        EntryKey gain = new("gain", []);
        ValueSet current = new(HashMap((iso, "400"), (gain, "2")));
        ValueSet preset = new(HashMap((iso, "800"), (gain, "2"), (new EntryKey("unknown", []), "1")));
        Assert.True(PresetShelf.Matches(preset, current, HashSet(iso)));
        Assert.False(PresetShelf.Matches(preset, current, HashSet(gain)));
        Assert.False(PresetShelf.Matches(preset, current, HashSet(iso, gain)));
    }
}
