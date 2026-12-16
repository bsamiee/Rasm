using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;
using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Settings;
using Rasm.Testing;
using Rasm.UI.Editing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Settings;

// --- [MODELS] --------------------------------------------------------------------------

[JsonPolymorphic(TypeDiscriminatorPropertyName = "$kind")]
[JsonDerivedType(typeof(Exposure.Manual), "manual")]
[JsonDerivedType(typeof(Exposure.Automatic), "auto")]
internal abstract record Exposure {
    internal sealed record Manual(int Gain, int Bias) : Exposure;

    internal sealed record Automatic(int Bias = 0) : Exposure;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ValueSetsTests {

    // --- [OVERLAYS]

    [Fact]
    public void SwitchingExposureKindsDiscardsFieldsThatShareANameWithTheOldKind() {
        Exposure current = new Exposure.Manual(3, 11);
        ValueSet automatic = new(HashMap((EntryKey.Named("camera", "$kind"), "\"auto\"")));
        Assert.Equal(new Exposure.Automatic(), automatic.Recalled("camera", current).ThrowIfFail());
    }

    [Fact]
    public Task APartialPresetPreservesEachSelectedCamerasOwnBias()
        => Gen.Int.Select(Gen.Int, static (gain, bias) => new Exposure.Manual(gain, bias)).Array[2, 12]
            .Select(Gen.Int).SampleAsync(static async (cameras, gain) => {
                CancellationToken token = TestContext.Current.CancellationToken;
                StateSource<Exposure.Manual> selection = StateSource.Merged(toSeq(cameras).Map(static camera => StateSource.Held(camera)).Strict());
                BindingGroup group = new([ValueBinding.Of("camera", cameras[0], selection)]);
                ValueSet correction = new(HashMap((EntryKey.Named("camera", nameof(Exposure.Manual.Gain)), gain.ToString(CultureInfo.InvariantCulture))));

                await group.Apply(correction, []).RunAsync(token);

                Assert.Equal(cameras.Select(camera => camera with { Gain = gain }), await selection.Read.RunAsync(token));
            });

    // --- [WRITES]

    [Fact]
    public async Task AnUnreadableFieldStopsTheWholeEditBeforeAnyPreferenceChanges() {
        Atom<Seq<int>> writes = Atom(Seq<int>());
        BindingGroup group = new([
            ValueBinding.Of("gain", 0, Preference.Of(IO.pure(3), value => writes.SwapIO(log => log.Add(value)).Map(unit)).State),
            ValueBinding.Of("iso", 0, Preference.Of(IO.pure(100), static _ => IO.fail<Unit>(Errors.Cancelled)).State),
        ]);
        ValueSet preset = new(HashMap((new EntryKey("gain", []), "7"), (new EntryKey("iso", []), "\"invalid\"")));
        await Expect.FailReasonAsync(group.Apply(preset, []), RhinoReason.Unreadable);
        Assert.Empty(writes.Value);
    }

    [Fact]
    public async Task ARejectedSecondBindingRestoresBothCamerasEvenWhenTheFirstEditMadeThemIndistinguishable() {
        CancellationToken token = TestContext.Current.CancellationToken;
        Exposure.Manual dim = new(1, 0);
        Exposure.Manual bright = new(9, 0);
        StateSource<Exposure.Manual> cameras = StateSource.Merged([StateSource.Held(dim), StateSource.Held(bright)]);
        Preference<int> locked = Preference.Of(IO.pure(5), static _ => IO.fail<Unit>(Fault.Of(RhinoReason.Unwritable, "iso")));
        BindingGroup group = new([ValueBinding.Of("camera", dim, cameras), ValueBinding.Of("iso", 5, locked.State)]);
        ValueSet edit = ValueSet.Read("""{"camera":{"Gain":4},"iso":9}""").ThrowIfFail();

        await Expect.FailReasonAsync(group.Apply(edit, []), RhinoReason.Unwritable);

        Assert.Equal(Seq(dim, bright), await cameras.Read.RunAsync(token));
    }

    // --- [DIFFERENCES]

    [Fact]
    public void SerializedUndoContainsOnlyFieldsThatDifferFromTheStartingValues()
        => s_values.Select(s_values, s_values).Sample(static (start, middle, end) => {
            ValueDiff composed = start.Diff(middle).Then(middle.Diff(end));
            using JsonDocument undo = JsonDocument.Parse(JsonSerializer.Serialize(composed.Inverse()));
            EntryKey[] changed = [.. start.Entries.Keys.Concat(end.Entries.Keys).Distinct().Where(key => start.Entries.Find(key) != end.Entries.Find(key))];

            Assert.Collection(undo.RootElement.EnumerateArray().Select(static fields => toHashMap(fields.EnumerateObject()
                    .SelectMany(static owner => owner.Value.EnumerateObject()
                        .Select(field => (EntryKey.Named(owner.Name, field.Name), field.Value.GetRawText()))))),
                before => Assert.Equal(end.Entries.Intersect(changed), before),
                after => Assert.Equal(start.Entries.Intersect(changed), after));
        });

    private static readonly Gen<ValueSet> s_values =
        Gen.Int[0, 4].Select(Gen.Int[0, 4]).Array[0, 6].Select(static pairs => new ValueSet(HashMap<EntryKey, string>().AddOrUpdateRange(
            pairs.Select(static pair => (EntryKey.Named("owner", pair.Item1.ToString(CultureInfo.InvariantCulture)), pair.Item2.ToString(CultureInfo.InvariantCulture))))));
}
