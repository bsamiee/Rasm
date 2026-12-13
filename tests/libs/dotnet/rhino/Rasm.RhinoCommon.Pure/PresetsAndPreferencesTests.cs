using System.Globalization;
using Rasm.RhinoCommon.Persistence;
using Rasm.Testing;
using Xunit;

[assembly: AssemblyFixture(typeof(Fixtures))]

namespace Rasm.RhinoCommon.Pure.Tests;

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
        PresetShelf shelf = new([stock], []);
        Assert.Equal(Some(stock), shelf.Current(captured, HashSet(iso)));
        Assert.Equal(None, shelf.Current(captured, []));
    }

    // --- [PRESET_BINDING]

    [Fact]
    public async Task PresetBindingSavesReplacesRenamesExportsImportsStepsAndDeletesOnDisk() {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        EntryKey key = EntryKey.Named("cam", "ev");
        ValueSet original = new(HashMap((key, "1")));
        ValueSet edited = new(HashMap((key, "3")));
        Ref<ValueSet> live = Ref(original);
        Preset stock = new(PresetName.Validated("Stock").ThrowIfFail(), new ValueSet(HashMap((key, "0"))));
        PresetBinding binding = new(folder, [stock], live.ValueIO, IO.pure(HashSet<EntryKey>()),
            incoming => live.Exchange(_ => incoming).Map(prior => prior.Diff(incoming)));

        PresetName custom = PresetName.Validated("Custom").ThrowIfFail();
        Preset saved = await binding.Save(custom).RunAsync(token);
        string path = saved.Saved.ThrowIfFail().FullName;
        Assert.True(File.Exists(path));
        Assert.Equal(original, saved.Values.ThrowIfFail());
        _ = await Expect.FailReasonAsync(binding.Save(PresetName.Validated("CUSTOM").ThrowIfFail()), RhinoReason.Taken);
        _ = await Expect.FailReasonAsync(binding.Save(stock.Name), RhinoReason.Taken);

        Assert.Equal(original, await live.Exchange(_ => edited).RunAsync(token));
        Preset replaced = await binding.Replace(saved).RunAsync(token);
        Assert.Equal(edited, replaced.Values.ThrowIfFail());

        PresetName name = PresetName.Validated("Renamed").ThrowIfFail();
        Preset renamed = await binding.Rename(replaced, name).RunAsync(token);
        Assert.Equal(name, renamed.Name);
        Assert.False(File.Exists(path));
        Assert.True(File.Exists(renamed.Saved.ThrowIfFail().FullName));

        ValueSet baseline = stock.Values.ThrowIfFail();
        Assert.Equal(edited.Diff(baseline), await binding.Stepped(1).RunAsync(token));
        Assert.Equal(baseline, live.Value);

        FileInfo exported = new(Path.Join(folder.FullName, "out", "Imported.json"));
        await PresetBinding.Export(renamed, exported).RunAsync(token);
        Assert.True(exported.Exists);
        Preset imported = await binding.Import(exported).RunAsync(token);
        Assert.Equal("Imported", (string)imported.Name);
        Assert.Equal(edited, imported.Values.ThrowIfFail());

        await PresetBinding.Delete(renamed).RunAsync(token);
        Assert.Equal(imported.Saved.ThrowIfFail().FullName, Assert.Single(Directory.EnumerateFiles(folder.FullName)));
        await PresetBinding.Delete(imported).RunAsync(token);
        Assert.Empty(Directory.EnumerateFiles(folder.FullName));
        _ = await Expect.FailReasonAsync(PresetBinding.Delete(stock), RhinoReason.Missing);
    }

    // --- [PREFERENCE]

    [Fact]
    public async Task PreferenceSkipsUnchangedWritesMapsProjectionsAndRollsBackFailedSwaps() {
        CancellationToken token = TestContext.Current.CancellationToken;
        Atom<Seq<int>> values = Atom(Seq(10));
        Preference<int> first = Preference.Property(() => values.Value[^1], value => ignore(values.Swap(prior => prior.Add(value))));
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
