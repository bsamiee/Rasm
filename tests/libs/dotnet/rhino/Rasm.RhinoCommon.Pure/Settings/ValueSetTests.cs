using System.Text.Json;
using System.Text.Json.Serialization;
using Rasm.Editing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Settings;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Settings;

// --- [FIXTURES] ------------------------------------------------------------------------

[JsonPolymorphic(TypeDiscriminatorPropertyName = "$kind")]
[JsonDerivedType(typeof(Manual), "manual")]
[JsonDerivedType(typeof(Automatic), "auto")]
internal abstract record Exposure {
    internal sealed record Manual(int Gain, int Bias) : Exposure;

    internal sealed record Automatic(int Bias = 0) : Exposure;
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ValueSetTests {

    // --- [OVERLAYS]

    [Fact]
    public void SwitchingExposureKindsDiscardsFieldsThatShareANameWithTheOldKind() {
        Exposure current = new Exposure.Manual(3, 11);
        ValueSet automatic = new(HashMap((EntryKey.Named("camera", "$kind"), "\"auto\"")));
        Assert.Equal(new Exposure.Automatic(), automatic.Recalled("camera", current).ThrowIfFail().State);
    }

    [Fact]
    public void JoinedEditsKeepOnlyTheFieldsTheyLeaveDifferent() {
        ValueSet start = ValueSet.Read("""{"gain":2,"iso":400,"look":"dusk"}""").ThrowIfFail();
        ValueSet middle = ValueSet.Read("""{"gain":5,"iso":800}""").ThrowIfFail();
        ValueSet end = ValueSet.Read("""{"gain":7,"iso":400,"camera":{"Bias":1}}""").ThrowIfFail();
        ValueDiff joined = start.Diff(middle).Then(middle.Diff(end));

        Assert.Equal("""[{"gain":2,"look":"dusk"},{"camera":{"Bias":1},"gain":7}]""", JsonSerializer.Serialize(joined));
        Assert.Equal("""[{"camera":{"Bias":1},"gain":7},{"gain":2,"look":"dusk"}]""", JsonSerializer.Serialize(joined.Inverse()));
    }

    // --- [MATCHES]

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
        ValueSet current = ValueSet.Read("""{"gain":2,"iso":400}""").ThrowIfFail();
        ValueSet preset = ValueSet.Read("""{"gain":2,"iso":800,"unknown":1}""").ThrowIfFail();
        Assert.True(preset.Matches(current, HashSet(new EntryKey("iso", []))));
        Assert.False(preset.Matches(current, HashSet(new EntryKey("gain", []))));
        Assert.False(preset.Matches(current, HashSet(new EntryKey("iso", []), new EntryKey("gain", []))));
    }

    // --- [WRITES]

    [Fact]
    public async Task AnUnreadableFieldStopsTheWholeEditBeforeAnyPreferenceChanges() {
        Atom<Seq<int>> writes = Atom(Seq<int>());
        ValueBinding bound = ValueBinding.Of("gain", Guid.NewGuid(), 0, Preference.Of(IO.pure(3), value => writes.SwapIO(log => log.Add(value)).Map(unit)).State)
            + ValueBinding.Of("iso", Guid.NewGuid(), 0, Preference.Of(IO.pure(100), static _ => IO.fail<Unit>(Errors.Cancelled)).State);
        ValueSet preset = new(HashMap((new EntryKey("gain", []), "7"), (new EntryKey("iso", []), "\"invalid\"")));
        await Expect.FailReasonAsync(bound.Apply(preset, []), RhinoReason.Unreadable);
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
        ValueBinding bound = ValueBinding.Of("camera", Guid.NewGuid(), dim, first)
            + ValueBinding.Of("camera", Guid.NewGuid(), bright, second)
            + ValueBinding.Of("iso", Guid.NewGuid(), 5, locked.State);
        ValueSet edit = ValueSet.Read("""{"camera":{"Gain":4},"iso":9}""").ThrowIfFail();
        Fault<RhinoReason> refused = await Expect.FailReasonAsync(bound.Apply(edit, []), RhinoReason.Unwritable);
        Assert.Equal(Seq(dim with { Gain = 4 }, bright with { Gain = 4 }), Assert.IsType<Seq<Exposure.Manual>>(refused.Subject));
        Assert.Equal(Seq(dim, bright), await cameras.RunAsync(token));
    }
}
