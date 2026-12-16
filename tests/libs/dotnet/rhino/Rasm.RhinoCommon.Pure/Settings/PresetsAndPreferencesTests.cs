using System.Text.Json;
using NodaTime;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Settings;
using Rasm.Testing;
using Xunit;

[assembly: AssemblyFixture(typeof(Fixtures))]

namespace Rasm.RhinoCommon.Pure.Tests.Settings;

public sealed class PresetsAndPreferencesTests(Fixtures fixtures) {
    public static TheoryData<string> UnsafeNames => ["", " ", ".", "..", "bad/name", "bad:name", "bad*name", "line\nbreak"];

    [Theory]
    [MemberData(nameof(UnsafeNames))]
    public void ANameThatWouldChangeOnDiskIsRefused(string raw)
        => Expect.FailedReason(PresetName.Validated(raw), RhinoReason.Unqualified);

    [Fact]
    public async Task RenamingAcrossTiersCannotOverwriteStockOrLoseTheStoredEdit() {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        PresetTier.Stored tier = new(new FolderAddress(FolderPath.From(folder.FullName).ThrowIfFail()), "looks");
        Preset stock = new(PresetName.Validated("Proof").ThrowIfFail(), ValueSet.Fields("gain", 1));
        Atom<int> gain = Atom(3);
        PresetBinding binding = new([new PresetTier.Stock([stock]), tier], IO.pure(Instant.FromUnixTimeSeconds(0)),
            gain.ValueIO.Map(static value => ValueSet.Fields("gain", value)), IO.pure(HashSet<EntryKey>()), static _ => IO.fail<ValueDiff>(Errors.Cancelled));
        Preset saved = await binding.Save(PresetName.Validated(" Draft ").ThrowIfFail(), tier).RunAsync(token);
        gain.Swap(static _ => 17);
        Preset edited = await binding.Replace(saved).RunAsync(token);
        await Expect.FailReasonAsync(binding.Rename(edited, PresetName.Validated(" pROOF ").ThrowIfFail()), RhinoReason.Taken);
        string file = Assert.Single(Directory.EnumerateFiles(Path.Join(folder.FullName, tier.Collection), "*.json"));
        Assert.Equal("Draft.json", Path.GetFileName(file));
        using JsonDocument reopened = JsonDocument.Parse(await File.ReadAllBytesAsync(file, token));
        Assert.Equal(17, reopened.RootElement.GetProperty("gain").GetInt32());
    }

    [Fact]
    public async Task CompetingSavesGiveOneWriterTheNameAndPreserveThatWritersValues() {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        PresetTier.Stored tier = new(new FolderAddress(FolderPath.From(folder.FullName).ThrowIfFail()), "looks");
        PresetName name = PresetName.Validated("Night").ThrowIfFail();
        TaskCompletionSource<Instant> stamp = new(TaskCreationOptions.RunContinuationsAsynchronously);
        async Task<(int Gain, Fin<Preset> Result)> Save(int gain) {
            using EnvIO scope = EnvIO.New(token: token);
            PresetBinding binding = new([tier], IO.liftAsync(env => stamp.Task.WaitAsync(env.Token)), IO.pure(ValueSet.Fields("gain", gain)),
                IO.pure(HashSet<EntryKey>()), static _ => IO.fail<ValueDiff>(Errors.Cancelled));
            return (gain, await binding.Save(name, tier).RunSafeAsync(scope));
        }

        Task<(int Gain, Fin<Preset> Result)> first = Save(3);
        Task<(int Gain, Fin<Preset> Result)> second = Save(19);
        stamp.SetResult(Instant.FromUnixTimeSeconds(0));
        (int Gain, Fin<Preset> Result)[] writers = await Task.WhenAll(first, second);
        int winner = Assert.Single(writers, static row => row.Result.IsSucc).Gain;
        Expect.FailedReason(Assert.Single(writers, static row => row.Result.IsFail).Result, RhinoReason.Taken);
        string file = Assert.Single(Directory.EnumerateFiles(Path.Join(folder.FullName, tier.Collection), "*.json"));
        using JsonDocument reopened = JsonDocument.Parse(await File.ReadAllBytesAsync(file, token));
        Assert.Equal(winner, reopened.RootElement.GetProperty("gain").GetInt32());
    }

    [Fact]
    public async Task AFailedPreferenceChangeUnwindsRepeatedWritesInReverseAndStopsBeforeTheNextOne() {
        Atom<Seq<int>> writes = Atom(Seq(3));
        Preference<int> gain = Preference.Of(writes.ValueIO.Map(static values => values[^1]), value => writes.SwapIO(values => values.Add(value)).Map(unit));
        Preference<int> locked = Preference.Of(IO.pure(8), static _ => IO.fail<Unit>(Fault.Of(RhinoReason.Unwritable, "iso")));
        await Expect.FailReasonAsync(Preference.Swap(gain.Swap(7), gain.Swap(7), gain.Swap(11), locked.Swap(9), gain.Swap(23)), RhinoReason.Unwritable);
        Assert.Equal(Seq(3, 7, 11, 7, 3), writes.Value);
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
        Assert.Equal(ValueDiff.Unchanged, PresetShelf.Preview(preset, current, HashSet(iso)));
    }
}
