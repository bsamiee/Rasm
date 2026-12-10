using System.Globalization;
using Rasm.Rhino.Persistence;
using Rasm.Testing;
using Xunit;

[assembly: AssemblyFixture(typeof(Fixtures))]

namespace Rasm.Rhino.Pure.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PresetsAndPreferencesTests(Fixtures fixtures) {

    // --- [PRESET_NAME]

    [Theory]
    [InlineData("Studio Warm", "Studio Warm")]
    [InlineData("  Draft 01  ", "Draft 01")]
    public void PresetNameTrimsValidNamesAndComparesCaseInsensitively(string raw, string expected) {
        PresetName parsed = PresetName.Validated(raw).ThrowIfFail();
        Assert.Equal(expected, (string)parsed);
        Assert.Equal(parsed, PresetName.Validated(expected.ToUpperInvariant()).ThrowIfFail());
    }

    [Theory]
    [InlineData("")]
    [InlineData("   ")]
    [InlineData("bad/name")]
    [InlineData("bad:name")]
    [InlineData("bad*name")]
    [InlineData("line\nbreak")]
    public void PresetNameRejectsBlankAndReservedCharacters(string raw) =>
        _ = Expect.FailedReason(PresetName.Validated(raw), RhinoReason.Unqualified);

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
        Assert.Equal(ValueDiff.Empty, PresetShelf.Preview(presetValues, captured, HashSet(iso)));

        Preset stock = new(PresetName.Validated("Daylight").ThrowIfFail(), presetValues);
        PresetShelf shelf = new([stock], []);
        Assert.Equal(Some(stock), shelf.Current(captured, HashSet(iso)));
        Assert.Equal(None, shelf.Current(captured, []));
    }

    // --- [PRESET_BINDING]

    [Fact]
    public async Task PresetBindingSavesReplacesRenamesExportsImportsStepsAndDeletesOnDisk() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        EntryKey key = EntryKey.Named("cam", "ev");
        Atom<ValueSet> live = Atom(new ValueSet(HashMap((key, "1"))));
        Preset stock = new(PresetName.Validated("Stock").ThrowIfFail(), new ValueSet(HashMap((key, "0"))));

        PresetBinding binding = new(
            folder,
            [stock],
            IO.lift(() => live.Value),
            IO.pure(HashSet<EntryKey>()),
            incoming => IO.lift(() => {
                ValueDiff diff = live.Value.Diff(incoming);
                _ = live.Swap(_ => incoming);
                return diff;
            }));

        PresetName custom = PresetName.Validated("Custom").ThrowIfFail();
        Preset saved = await binding.Save(custom).RunAsync(TestContext.Current.CancellationToken);
        Assert.True(saved.File.Exists(static file => File.Exists(file.FullName)));
        _ = await Expect.FailReasonAsync(binding.Save(custom), RhinoReason.Taken);
        _ = await Expect.FailReasonAsync(binding.Save(stock.Name), RhinoReason.Taken);

        _ = live.Swap(_ => new ValueSet(HashMap((key, "3"))));
        Preset replaced = await binding.Replace(saved).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(live.Value, replaced.Values.ThrowIfFail());

        PresetName renamedName = PresetName.Validated("Renamed").ThrowIfFail();
        Preset renamed = await binding.Rename(replaced, renamedName).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(renamedName, renamed.Name);
        Assert.True(saved.File.Exists(static f => !File.Exists(f.FullName)));

        ValueDiff stepped = await binding.Stepped(1).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(new ValueSet(HashMap((key, "3"))).Diff(stock.Values.ThrowIfFail()), stepped);
        Assert.Equal(stock.Values.ThrowIfFail(), live.Value);

        FileInfo exported = new(Path.Combine(folder.FullName, "out", "Imported.json"));
        await PresetBinding.Export(renamed, exported).RunAsync(TestContext.Current.CancellationToken);
        Assert.True(exported.Exists);

        Preset imported = await binding.Import(exported).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal("Imported", (string)imported.Name);
        Assert.Equal(renamed.Values.ThrowIfFail(), imported.Values.ThrowIfFail());

        await PresetBinding.Delete(renamed).RunAsync(TestContext.Current.CancellationToken);
        await PresetBinding.Delete(imported).RunAsync(TestContext.Current.CancellationToken);
        _ = await Expect.FailReasonAsync(PresetBinding.Delete(stock), RhinoReason.Missing);
    }

    // --- [PREFERENCE]

    [Fact]
    public async Task PreferenceSkipsUnchangedWritesMapsProjectionsAndRollsBackFailedSwaps() {
        Atom<int> writes = Atom(0);
        Atom<int> first = Atom(10);
        Preference<int> firstPref = Preference.Property(() => first.Value, v => {
            _ = writes.Swap(static n => n + 1);
            _ = first.Swap(_ => v);
        });
        Preference<string> mapped = firstPref.Map(
            static n => n.ToString(CultureInfo.InvariantCulture),
            static s => int.Parse(s, CultureInfo.InvariantCulture));

        await firstPref.Write(10).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(0, writes.Value);

        await mapped.Write("15").RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(15, first.Value);
        Assert.Equal(1, writes.Value);

        Preference<int> failingSecond = Preference.Of(
            IO.pure(20),
            static _ => IO.fail<Unit>(Fault.Of(RhinoReason.Unwritable, "second")));

        _ = await Expect.FailReasonAsync(Preference.Swap(firstPref.Swap(99), failingSecond.Swap(88)), RhinoReason.Unwritable);
        Assert.Equal(15, first.Value);

        IO<Unit> restore = await Preference.Swap(firstPref.Swap(42)).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(42, first.Value);
        await restore.RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(15, first.Value);
    }
}
