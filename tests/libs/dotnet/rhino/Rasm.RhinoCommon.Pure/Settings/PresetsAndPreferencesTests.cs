using System.Globalization;
using NodaTime;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Testing;
using Xunit;

[assembly: AssemblyFixture(typeof(Fixtures))]

namespace Rasm.RhinoCommon.Pure.Tests.Settings;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PresetsAndPreferencesTests(Fixtures fixtures) {

    // --- [PRESET_NAME]

    [Fact]
    public void PresetNameTrimsValidNamesAndComparesCaseInsensitively() {
        PresetName parsed = PresetName.Validated("  Draft 01  ").ThrowIfFail();
        Assert.Equal("Draft 01", (string)parsed);
        Assert.Equal(parsed, PresetName.Validated("DRAFT 01").ThrowIfFail());
    }

    [Theory]
    [InlineData("")]
    [InlineData("   ")]
    [InlineData("bad/name")]
    [InlineData("bad:name")]
    [InlineData("bad*name")]
    [InlineData("line\nbreak")]
    public void PresetNameRejectsBlankAndReservedCharacters(string raw)
        => _ = Expect.FailedReason(PresetName.Validated(raw), RhinoReason.Unqualified);

    // --- [PRESET_SHELF]

    [Fact]
    public void PresetShelfPreviewAndMatchIgnoreLockedKeys() {
        EntryKey exposure = EntryKey.Named("cam", "exposure");
        EntryKey iso = EntryKey.Named("cam", "iso");
        ValueSet presetValues = new(HashMap((exposure, "2"), (iso, "400")));
        ValueSet captured = new(HashMap((exposure, "2"), (iso, "800")));

        Assert.False(PresetShelf.Matches(presetValues, captured, []));
        Assert.True(PresetShelf.Matches(presetValues, captured, HashSet(iso)));
        Assert.False(PresetShelf.Matches(presetValues, captured, HashSet(exposure, iso)));
        Assert.Equal(ValueDiff.Unchanged, PresetShelf.Preview(presetValues, captured, HashSet(iso)));

        Preset stock = new(PresetName.Validated("Daylight").ThrowIfFail(), presetValues);
        PresetTier.Stock tier = new([stock]);
        PresetShelf shelf = new([(tier, tier.Presets)]);
        Assert.Equal(Some(stock), shelf.Current(captured, HashSet(iso)));
        Assert.Equal(None, shelf.Current(captured, []));
    }

    // --- [PRESET_BINDING]

    [Fact]
    public async Task PresetBindingSavesReplacesRenamesExportsImportsStepsAndDeletesOnDisk() {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string presets = Path.Join(folder.FullName, "presets");
        EntryKey key = EntryKey.Named("cam", "ev");
        ValueSet original = new(HashMap((key, "1")));
        ValueSet edited = new(HashMap((key, "3")));
        Ref<ValueSet> live = Ref(original);
        Preset stock = new(PresetName.Validated("Stock").ThrowIfFail(), new ValueSet(HashMap((key, "0"))));
        PresetTier.Stored stored = new(new FolderAddress(FolderPath.From(folder.FullName).ThrowIfFail()), "presets");
        PresetBinding binding = new([new PresetTier.Stock([stock]), stored], IO.pure(Instant.FromUnixTimeSeconds(0)), live.ValueIO, IO.pure(HashSet<EntryKey>()),
            incoming => live.Exchange(_ => incoming).Map(prior => prior.Diff(incoming)));

        PresetName custom = PresetName.Validated("Custom").ThrowIfFail();
        Preset saved = await binding.Save(custom, stored).RunAsync(token);
        string path = Path.Join(presets, "Custom.json");
        Assert.True(File.Exists(path));
        Assert.Equal(Some(stored), saved.Tier);
        Assert.Equal(original, saved.Values.ThrowIfFail());
        _ = await Expect.FailReasonAsync(binding.Save(PresetName.Validated("CUSTOM").ThrowIfFail(), stored), RhinoReason.Taken);
        _ = await Expect.FailReasonAsync(binding.Save(stock.Name, stored), RhinoReason.Taken);

        Assert.Equal(original, await live.Exchange(_ => edited).RunAsync(token));
        Preset replaced = await binding.Replace(saved).RunAsync(token);
        Assert.Equal(edited, replaced.Values.ThrowIfFail());

        PresetName name = PresetName.Validated("Renamed").ThrowIfFail();
        Preset renamed = await binding.Rename(replaced, name).RunAsync(token);
        Assert.Equal(name, renamed.Name);
        Assert.False(File.Exists(path));
        Assert.True(File.Exists(Path.Join(presets, "Renamed.json")));

        ValueSet baseline = stock.Values.ThrowIfFail();
        Assert.Equal(edited.Diff(baseline), await binding.Stepped(1).RunAsync(token));
        Assert.Equal(baseline, live.Value);

        FilePath exported = FilePath.From(Path.Join(folder.FullName, "out", "Imported.json")).ThrowIfFail();
        await PresetBinding.Export(renamed, exported).RunAsync(token);
        Assert.True(File.Exists(exported.To()));
        Preset imported = await binding.Import(exported, stored).RunAsync(token);
        Assert.Equal("Imported", (string)imported.Name);
        Assert.Equal(edited, imported.Values.ThrowIfFail());

        await binding.Delete(renamed).RunAsync(token);
        Assert.Equal(Path.Join(presets, "Imported.json"), Assert.Single(Directory.EnumerateFiles(presets, "*.json")));
        await binding.Delete(imported).RunAsync(token);
        Assert.Empty(Directory.EnumerateFiles(presets, "*.json"));
        _ = await Expect.FailReasonAsync(binding.Delete(stock), RhinoReason.Missing);
    }

    // --- [PREFERENCE]

    [Fact]
    public async Task PreferenceSkipsUnchangedWritesMapsProjectionsAndRollsBackFailedSwaps() {
        CancellationToken token = TestContext.Current.CancellationToken;
        Atom<Seq<int>> values = Atom(Seq(10));
        Preference<int> first = Preference.Of(IO.lift(() => values.Value[^1]), value => IO.lift(() => ignore(values.Swap(prior => prior.Add(value)))));
        Preference<string> mapped = first.Map(
            static value => value.ToString(CultureInfo.InvariantCulture),
            static text => int.Parse(text, CultureInfo.InvariantCulture));

        await first.Write(10).RunAsync(token);
        Assert.Equal(Seq(10), values.Value);
        await mapped.Write("15").RunAsync(token);
        Assert.Equal(Seq(10, 15), values.Value);

        Preference<int> second = Preference.Of(IO.pure(20), static _ => IO.fail<Unit>(Fault.Of(RhinoReason.Unwritable, "second")));
        _ = await Expect.FailReasonAsync(Preference.Swap(first.Swap(99), second.Swap(88)), RhinoReason.Unwritable);
        Assert.Equal(Seq(10, 15, 99, 15), values.Value);

        IO<Unit> restore = await Preference.Swap(first.Swap(42)).RunAsync(token);
        Assert.Equal(42, values.Value[^1]);
        await restore.RunAsync(token);
        Assert.Equal(Seq(10, 15, 99, 15, 42, 15), values.Value);
    }
}
