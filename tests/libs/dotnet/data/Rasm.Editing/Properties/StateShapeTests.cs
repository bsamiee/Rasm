using System.Collections.Generic;
using System.Text.Json;
using System.Text.Json.Nodes;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Testing;
using Wacton.Unicolour;
using Xunit;
using Xunit.Sdk;

namespace Rasm.Editing.Tests.Properties;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed record Deferred(double Amount) {
    [MethodShape]
    public static Fin<Deferred> Now(int amount) => new Deferred(amount);

    [MethodShape]
    public static Task<Fin<Deferred>> LaterAsync(double amount) => Task.FromResult<Fin<Deferred>>(new Deferred(amount));
}

internal sealed record Delays {
    public NodaTime.Duration Rest { get; init; } = NodaTime.Duration.FromMilliseconds(700);
    public NodaTime.Duration Held { get; init; } = NodaTime.Duration.FromMilliseconds(500);
    public Option<NodaTime.Duration> Repeat { get; init; } = Some(NodaTime.Duration.FromSeconds(2));
}

internal sealed class PageMargins {
    public int Left { get; } = 12;
}

internal sealed record Seeded(double Amount) {
    [MethodShape]
    public static Seeded Default() => new(0.5d);
}

internal sealed class Titled {
    public required string Title { get; init; }
    public int Size { get; init; }
}

internal sealed class Probed(string hex) : Unicolour(hex) {
    public double Unread => throw FailException.ForFailure($"a walk read a derived getter of {this}");
}

internal sealed record Tinted(Probed Tint) {
    public static Tinted Default { get; } = new(new Probed("#808080"));
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class StateShapeTests {

    // --- [MEMBERS]

    [Fact]
    public void AQuantityUsesItsSpatialPowerAndOnlyDurationsCarryASecondsUnit() {
        Assert.Equal(new Notation.Spatial(4), Assert.Single(Assert.IsType<StateShape.Value>(StateShape.Of<UnitsNet.AreaMomentOfInertia>()).Notation.ToSeq()));
        Assert.Equal(new Notation.Spatial(-2), Assert.Single(Assert.IsType<StateShape.Value>(StateShape.Of<UnitsNet.ReciprocalArea>()).Notation.ToSeq()));
        Assert.True(Assert.IsType<StateShape.Value>(StateShape.Of<NodaTime.Instant>()).Notation.IsNone);
        Assert.Equal(new Notation.Time(NodaTime.Duration.FromSeconds(1)), Assert.Single(Assert.IsType<StateShape.Value>(StateShape.Of<NodaTime.Duration>()).Notation.ToSeq()));
    }

    [Fact]
    public void AWalkStopsAtAColourWithoutReadingItsDerivedGetters() => Assert.Equal<Key>([new Key.Named(nameof(Tinted.Tint))], Property.Derived<Tinted>().Map(static property => property.Key));

    [Fact]
    public void RebuildingARecordKeepsTheOtherInitializersAndLeavesTheOriginalUntouched() {
        Delays original = new() { Held = NodaTime.Duration.FromSeconds(3) };
        StateMember<Delays, NodaTime.Duration> rest = Assert.IsType<StateMember<Delays, NodaTime.Duration>>(
            Assert.Single(StateShape.Of<Delays>().Stored, static member => string.Equals(member.Name, nameof(Delays.Rest), StringComparison.Ordinal)));
        NodaTime.Duration delay = NodaTime.Duration.FromSeconds(5);
        Delays changed = Assert.Single(rest.Set.ToSeq())(original, delay).ThrowIfFail();

        Assert.Equal(original with { Rest = delay }, changed);
        Assert.Equal(new Delays().Rest, original.Rest);
    }

    // --- [CONSTRUCTION]

    [Fact]
    public void AnOmittedOptionKeepsItsInitializerAndAnExplicitNoneClearsIt() {
        StateShape shape = StateShape.Of<Delays>();
        Delays declared = new();
        Delays waiting = declared with { Held = NodaTime.Duration.FromSeconds(3) };
        Delays cleared = waiting with { Repeat = None };
        StateShape.Maybe optional = Assert.IsType<StateShape.Maybe>(StateShape.Of<Option<Delays>>());

        Assert.Equal(declared, Assert.IsType<Delays>(Assert.Single(optional.Instance.ToSeq())));
        Assert.Equal(declared, shape.Built<Delays>(static _ => None).ThrowIfFail());
        Assert.Equal(waiting, shape.Built<Delays>(member => member.Key is Key.Named(nameof(Delays.Held)) ? member.Held(waiting) : None).ThrowIfFail());
        Assert.Equal(cleared, shape.Built<Delays>(member => member.Held(cleared)).ThrowIfFail());
    }

    [Fact]
    public void EnablingAnOptionalRecordUsesItsParameterlessConstructorDefaults() {
        StateShape.Maybe optional = Assert.IsType<StateShape.Maybe>(StateShape.Of<Option<PageMargins>>());

        Assert.Equal(12, Assert.IsType<PageMargins>(Assert.Single(optional.Instance.ToSeq())).Left);
    }

    [Fact]
    public void EnablingAnOptionalRecordUsesItsDeclaredFactory() {
        StateShape.Maybe optional = Assert.IsType<StateShape.Maybe>(StateShape.Of<Option<Seeded>>());
        Seeded seeded = Assert.IsType<Seeded>(Assert.Single(optional.Instance.ToSeq()));

        Assert.Equal(0.5d, seeded.Amount);
    }

    [Fact]
    public void AnAsynchronousFactoryIsNeverOfferedBesideTheSynchronousOnes() {
        StateShape shape = StateShape.Of<Deferred>();

        Assert.True(shape.Factory<Deferred, int>().IsSome);
        Assert.True(shape.Factory<Deferred, double>().IsNone);
    }

    [Fact]
    public void BuildingWithoutARequiredMemberNamesTheMissingMember() {
        Fault<EditingReason> missing = Expect.FailedReason(StateShape.Of<Titled>().Built<Titled>(static _ => None), EditingReason.Missing);

        Assert.Equal(new Key.Named(nameof(Titled.Title)), missing.Subject);
    }

    // --- [MAPPINGS]

    [Fact]
    public void AMapRoundTripsDistinctKeysWithEqualValues() {
        ImmutableDictionary<string, int> input = ImmutableDictionary<string, int>.Empty.Add("Upper", 7).Add("Lower", 7);
        StateShape.Mapping mapping = Assert.IsType<StateShape.Mapping>(StateShape.Of<ImmutableDictionary<string, int>>());
        object restored = mapping.ToEntries(input).Bind(mapping.FromEntries).ThrowIfFail();

        Assert.Equal(input, Assert.IsType<ImmutableDictionary<string, int>>(restored));
    }

    [Fact]
    public void ReplacingAnEquivalentKeyKeepsTheMapComparersAndTheOriginal() {
        StringComparer keys = StringComparer.OrdinalIgnoreCase;
        StringComparer values = StringComparer.Ordinal;
        ImmutableDictionary<string, string> input = ImmutableDictionary.Create<string, string>(keys, values).Add("x", "a");
        ImmutableDictionary<string, string> updated = Replace(input);

        Assert.Same(values, updated.ValueComparer);
        _ = Replace(new Dictionary<string, string>(keys) { ["x"] = "a" });
        _ = Replace(new SortedDictionary<string, string>(keys) { ["x"] = "a" });

        static T Replace<T>(T held) where T : IReadOnlyDictionary<string, string> {
            StateShape.Mapping mapping = Assert.IsType<StateShape.Mapping>(StateShape.Of<T>());
            DictionaryForm<T, string, string> form = Assert.IsType<DictionaryForm<T, string, string>>(mapping.Indexed);
            T put = Assert.Single(form.Put.ToSeq())(held, "X", "A");

            Assert.Equal("a", held["x"]);
            Assert.Equal("A", Assert.Single(put).Value);
            Assert.Equal(put["X"], put["x"]);
            return put;
        }
    }

    [Fact]
    public void ANullEntrySurvivesReplacementAndRoundTripWithoutBecomingAMissingKey() {
        Dictionary<string, string?> input = new(StringComparer.OrdinalIgnoreCase) { ["x"] = "before" };
        StateShape.Mapping mapping = Assert.IsType<StateShape.Mapping>(StateShape.Of<Dictionary<string, string?>>());
        DictionaryForm<Dictionary<string, string?>, string, string?> form = Assert.IsType<DictionaryForm<Dictionary<string, string?>, string, string?>>(mapping.Indexed);
        Dictionary<string, string?> put = Assert.Single(form.Put.ToSeq())(input, "X", null);

        Assert.Null(Assert.Single(put).Value);
        Assert.True(put.ContainsKey("x"));
        Assert.Null(Assert.Single(form.ToEntries(put).ThrowIfFail()).Value);
        object restored = form.FromEntries([("x", null)]).ThrowIfFail();
        Assert.Null(Assert.Single(Assert.IsType<Dictionary<string, string?>>(restored)).Value);
    }

    [Fact]
    public void ANullValueCannotStandForAnInteger() {
        StateShape.Mapping mapping = Assert.IsType<StateShape.Mapping>(StateShape.Of<Dictionary<string, int>>());

        Expect.FailedReason(mapping.FromEntries([("x", null)]), EditingReason.Unfit);
    }

    // --- [ROUND_TRIPS]

    [Fact]
    public void AGeneratedUnionRoundTripsItsCaseAndPayloadWhenOpenedByType() {
        StateShape.Cases cases = Assert.IsType<StateShape.Cases>(StateShape.Of(typeof(ScaleCurve)));
        ScaleCurve original = new ScaleCurve.Power(2.5d);
        (int index, object payload) = Assert.Single(cases.Unmarshal(original).ToSeq());

        Assert.Equal(original, Assert.Single(cases.Marshal(index, payload).ToSeq()));
    }

    [Fact]
    public void ASavedValueReopensThroughItsDeclaredFactoryAndOneOutsideItsDomainIsRefused() {
        Easing value = Easing.Validated(0.2d, -0.1d, 0.7d, 1.3d).ThrowIfFail();
        JsonObject json = Assert.IsType<JsonObject>(JsonSerializer.SerializeToNode(value));

        Assert.Equal(value, json.Deserialize<Easing>());
        Assert.Equal(value, StateShape.Of<Easing>().Built<Easing>(member => member.Held(value)).ThrowIfFail());

        json[nameof(Easing.X2)] = JsonSerializer.SerializeToNode(2d);
        _ = Assert.Throws<JsonException>(() => json.Deserialize<Easing>());
    }
}
