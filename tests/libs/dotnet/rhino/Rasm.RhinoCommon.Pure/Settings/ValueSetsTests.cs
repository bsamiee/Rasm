using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;
using CsCheck;
using NodaTime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Settings;
using Rasm.Testing;
using Rasm.Presentation.Editing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Settings;

// --- [MODELS] --------------------------------------------------------------------------

[JsonPolymorphic(TypeDiscriminatorPropertyName = "$kind")]
[JsonDerivedType(typeof(Manual), "manual")]
[JsonDerivedType(typeof(Automatic), "auto")]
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
    public Task APartialPresetKeepsEachCamerasBiasAndUndoRestoresEachOriginalGain()
        => Gen.Int.Select(Gen.Int, static (gain, bias) => new Exposure.Manual(gain, bias)).Array[2, 12]
            .Select(Gen.Int).SampleAsync(static async (cameras, gain) => {
                CancellationToken token = TestContext.Current.CancellationToken;
                Seq<StateSource<Exposure.Manual>> states = toSeq(cameras).Map(static camera => StateSource.Held(camera)).Strict();
                IO<Seq<Exposure.Manual>> selection = StateSource.Merged(states).Read;
                BindingGroup group = new(states.Map((state, index) => ValueBinding.Of("camera", Guid.NewGuid(), cameras[index], state)).Strict());
                HistoryBinding history = new(Guid.NewGuid(), nameof(Exposure), group, new HistoryScope.ApplicationScope(Atom(HashMap<Guid, ValueHistory>())),
                    HistoryLimits.Default, IO.pure(Instant.FromUnixTimeSeconds(0)));
                ValueDiff changed = await history.Commit(ValueSet.Fields("camera", new { Gain = gain }), []).RunAsync(token);
                Assert.Equal(cameras.Count(camera => camera.Gain != gain), changed.Changes.Count);
                Assert.Equal(cameras.Select(camera => camera with { Gain = gain }), await selection.RunAsync(token));
                await history.Undo.RunAsync(token);
                Assert.Equal(cameras, await selection.RunAsync(token));
            });

    // --- [WRITES]

    [Fact]
    public async Task AnUnreadableFieldStopsTheWholeEditBeforeAnyPreferenceChanges() {
        Atom<Seq<int>> writes = Atom(Seq<int>());
        BindingGroup group = new([
            ValueBinding.Of("gain", Guid.NewGuid(), 0, Preference.Of(IO.pure(3), value => writes.SwapIO(log => log.Add(value)).Map(unit)).State),
            ValueBinding.Of("iso", Guid.NewGuid(), 0, Preference.Of(IO.pure(100), static _ => IO.fail<Unit>(Errors.Cancelled)).State),
        ]);
        ValueSet preset = new(HashMap((new EntryKey("gain", []), "7"), (new EntryKey("iso", []), "\"invalid\"")));
        await Expect.FailReasonAsync(group.Apply(preset, []), RhinoReason.Unreadable);
        Assert.Empty(writes.Value);
    }

    [Fact]
    public async Task ARejectedWriteRestoresBothCamerasEvenWhenTheEditMadeThemIndistinguishable() {
        CancellationToken token = TestContext.Current.CancellationToken;
        Exposure.Manual dim = new(1, 0);
        Exposure.Manual bright = new(9, 0);
        StateSource<Exposure.Manual> first = StateSource.Held(dim);
        StateSource<Exposure.Manual> second = StateSource.Held(bright);
        IO<Seq<Exposure.Manual>> cameras = StateSource.Merged(Seq(first, second)).Read;
        Preference<int> locked = Preference.Of(IO.pure(5), _ => cameras.Bind(held => IO.fail<Unit>(Fault.Of(RhinoReason.Unwritable, held))));
        BindingGroup group = new([
            ValueBinding.Of("camera", Guid.NewGuid(), dim, first),
            ValueBinding.Of("camera", Guid.NewGuid(), bright, second),
            ValueBinding.Of("iso", Guid.NewGuid(), 5, locked.State),
        ]);
        ValueSet edit = ValueSet.Read("""{"camera":{"Gain":4},"iso":9}""").ThrowIfFail();
        Fault<RhinoReason> refused = await Expect.FailReasonAsync(group.Apply(edit, []), RhinoReason.Unwritable);
        Assert.Equal(Seq(dim with { Gain = 4 }, bright with { Gain = 4 }), Assert.IsType<Seq<Exposure.Manual>>(refused.Subject));
        Assert.Equal(Seq(dim, bright), await cameras.RunAsync(token));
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
