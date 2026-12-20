using System.Collections.Generic;
using System.Text.Json;
using System.Text.Json.Nodes;
using Rasm.Testing;
using Rasm.Presentation.Controls;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Media;
using Rasm.Presentation.Mounting;
using Rasm.Presentation.Plotting;
using Rasm.Presentation.Styling;
using Wacton.Unicolour;
using Xunit;
using Xunit.Sdk;

namespace Rasm.Presentation.Tests.Editing.Properties;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed class PageMargins {
    public int Left { get; } = 12;
}

internal sealed class Titled {
    public required string Title { get; init; }
    public int Size { get; init; }
}

internal sealed record Deferred(double Amount) {
    [MethodShape]
    public static Fin<Deferred> Now(int amount) => new Deferred(amount);

    [MethodShape]
    public static Task<Fin<Deferred>> LaterAsync(double amount) => Task.FromResult<Fin<Deferred>>(new Deferred(amount));
}

internal sealed class Probed(string hex) : Unicolour(hex) {
    public double Unread => throw FailException.ForFailure($"a walk read a derived getter of {this}");
}

internal sealed record Tinted(Probed Tint) {
    public static Tinted Default { get; } = new(new Probed("#808080"));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class StateShapeTests {
    [Fact]
    public void AWalkStopsAtAColourWithoutReadingItsDerivedGetters() => Assert.Equal<Key>([new Key.Named(nameof(Tinted.Tint))], Property.Derived<Tinted>().Map(static property => property.Key));

    [Fact]
    public void EnablingAnOptionalRecordUsesItsParameterlessConstructorDefaults() {
        StateShape.Maybe optional = Assert.IsType<StateShape.Maybe>(StateShape.Of<Option<PageMargins>>());

        Assert.Equal(12, Assert.IsType<PageMargins>(Assert.Single(optional.Instance.ToSeq())).Left);
    }

    [Fact]
    public void EnablingAnOptionalRecordUsesItsDeclaredFactory() {
        StateShape.Maybe optional = Assert.IsType<StateShape.Maybe>(StateShape.Of<Option<Specimen>>());
        Specimen seeded = Assert.IsType<Specimen>(Assert.Single(optional.Instance.ToSeq()));

        Assert.Equal(0.5d, seeded.Amount);
    }

    [Fact]
    public void AMapRoundTripsDistinctKeysWithEqualValues() {
        ImmutableDictionary<string, int> input = ImmutableDictionary<string, int>.Empty.Add("Upper", 7).Add("Lower", 7);
        StateShape.Mapping mapping = Assert.IsType<StateShape.Mapping>(StateShape.Of<ImmutableDictionary<string, int>>());
        object restored = mapping.Indexed.ToEntries(input).Bind(mapping.Indexed.FromEntries).ThrowIfFail();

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

        Expect.FailedReason(mapping.Indexed.FromEntries([("x", null)]), PresentationReason.Unfit);
    }

    [Fact]
    public void AnAsynchronousFactoryIsNeverOfferedBesideTheSynchronousOnes() {
        StateShape shape = StateShape.Of<Deferred>();

        Assert.True(shape.Factory<Deferred, int>().IsSome);
        Assert.True(shape.Factory<Deferred, double>().IsNone);
    }

    [Fact]
    public void BuildingWithoutARequiredMemberNamesTheMissingMember() {
        Fault<PresentationReason> missing = Expect.FailedReason(StateShape.Of<Titled>().Built<Titled>(static _ => None), PresentationReason.Missing);

        Assert.Equal(new Key.Named(nameof(Titled.Title)), missing.Subject);
    }

    [Fact]
    public void AGeneratedUnionRoundTripsItsCaseAndPayloadWhenOpenedByType() {
        StateShape.Cases cases = Assert.IsType<StateShape.Cases>(StateShape.Of(typeof(ScaleCurve)));
        ScaleCurve original = new ScaleCurve.Power(2.5d);
        (int index, object payload) = Assert.Single(cases.Unmarshal(original).ToSeq());

        Assert.Equal(original, Assert.Single(cases.Marshal(index, payload).ToSeq()));
    }

    [Fact]
    public void RebuildingARecordKeepsTheOtherInitializersAndLeavesTheOriginalUntouched() {
        Waits original = new() { Held = NodaTime.Duration.FromSeconds(3) };
        StateMember<Waits, NodaTime.Duration> rest = Assert.IsType<StateMember<Waits, NodaTime.Duration>>(
            Assert.Single(StateShape.Of<Waits>().Stored, static member => string.Equals(member.Name, nameof(Waits.Rest), StringComparison.Ordinal)));
        NodaTime.Duration delay = NodaTime.Duration.FromSeconds(5);
        Waits changed = Assert.Single(rest.Set.ToSeq())(original, delay).ThrowIfFail();

        Assert.Equal(original with { Rest = delay }, changed);
        Assert.Equal(new Waits().Rest, original.Rest);
    }

    [Fact]
    public void ValidatedValuesRoundTripThroughJsonAndTheirDeclaredFactories() {
        RoundTrip(IconSet.Validated(14f, 1.5f).ThrowIfFail());
        RoundTrip(Corners.Validated(0f, 2f, 4f, 8f).ThrowIfFail());
        RoundTrip(AxisRange.Validated(5f, -2f).ThrowIfFail());
        RoundTrip(Summary.Validated(-1f, 2f, 3f, 5f, 8f).ThrowIfFail());
        RoundTrip(Easing.Validated(0.2d, -0.1d, 0.7d, 1.3d).ThrowIfFail());

        static void RoundTrip<T>(T value) where T : notnull {
            Assert.Equal(value, JsonSerializer.Deserialize<T>(JsonSerializer.SerializeToUtf8Bytes(value)));
            Assert.Equal(value, StateShape.Of<T>().Built<T>(member => member.Held(value)).ThrowIfFail());
        }
    }

    [Fact]
    public void JsonRejectsValuesOutsideTheDeclaredDomain() {
        Rejected(IconSet.Lucide, nameof(IconSet.Grid), 0f);
        Rejected(Corners.Validated(0f, 2f, 4f, 8f).ThrowIfFail(), nameof(Corners.TopLeft), -1f);
        Rejected(AxisRange.Unit, nameof(AxisRange.To), AxisRange.Unit.From);
        Rejected(Summary.Validated(-1f, 2f, 3f, 5f, 8f).ThrowIfFail(), nameof(Summary.Maximum), 4f);
        Rejected(Easing.Ease, nameof(Easing.X2), 2d);

        static void Rejected<T, TValue>(T valid, string member, TValue value) where T : notnull {
            JsonObject json = Assert.IsType<JsonObject>(JsonSerializer.SerializeToNode(valid));
            Assert.True(json.ContainsKey(member));
            Assert.Equal(valid, json.Deserialize<T>());
            json[member] = JsonSerializer.SerializeToNode(value);
            _ = Assert.Throws<JsonException>(() => json.Deserialize<T>());
        }
    }
}
