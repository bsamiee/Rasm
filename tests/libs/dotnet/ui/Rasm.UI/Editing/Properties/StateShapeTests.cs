using System.Text.Json;
using Rasm.UI.Controls;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Media;
using Rasm.UI.Mounting;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Xunit;

namespace Rasm.UI.Tests.Editing.Properties;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed class PageMargins {
    public int Left { get; } = 12;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class StateShapeTests {
    [Fact]
    public void EnablingAnOptionalRecordUsesItsParameterlessConstructorDefaults() {
        StateShape.Maybe optional = Assert.IsType<StateShape.Maybe>(StateShape.Of<Option<PageMargins>>());

        Assert.Equal(new PageMargins().Left, Assert.IsType<PageMargins>(Assert.Single(optional.Instance.ToSeq())).Left);
    }

    [Fact]
    public void EnablingAnOptionalRecordUsesItsDeclaredFactory() {
        StateShape.Maybe optional = Assert.IsType<StateShape.Maybe>(StateShape.Of<Option<Specimen>>());
        Specimen seeded = Assert.IsType<Specimen>(Assert.Single(optional.Instance.ToSeq()));

        Assert.Equal(Specimen.Default().Amount, seeded.Amount);
    }

    [Fact]
    public void AMapRoundTripsDistinctKeysWithEqualValues() {
        ImmutableDictionary<string, int> input = ImmutableDictionary<string, int>.Empty.Add("Upper", 7).Add("Lower", 7);
        StateShape.Mapping mapping = Assert.IsType<StateShape.Mapping>(StateShape.Of<ImmutableDictionary<string, int>>());
        object restored = mapping.Indexed.ToEntries(input).Bind(mapping.Indexed.FromEntries).ThrowIfFail();

        Assert.Equal(input, Assert.IsType<ImmutableDictionary<string, int>>(restored));
    }

    [Fact]
    public void AGeneratedUnionRoundTripsItsCaseAndPayloadWhenOpenedByType() {
        StateShape.Cases cases = Assert.IsType<StateShape.Cases>(StateShape.Of(typeof(ScaleCurve)));
        ScaleCurve original = new ScaleCurve.Power(2.5d);
        (int index, object payload) = Assert.Single(cases.Unmarshal(original).ToSeq());

        Assert.Same(cases, StateShape.Of<ScaleCurve>());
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
        Assert.Throws<JsonException>(static () => JsonSerializer.Deserialize<IconSet>("""{"Grid":0,"Stem":1}"""));
        Assert.Throws<JsonException>(static () => JsonSerializer.Deserialize<Corners>("""{"TopLeft":-1}"""));
        Assert.Throws<JsonException>(static () => JsonSerializer.Deserialize<AxisRange>("""{"From":1,"To":1}"""));
        Assert.Throws<JsonException>(static () => JsonSerializer.Deserialize<Summary>("""{"Minimum":1,"Maximum":-1}"""));
        Assert.Throws<JsonException>(static () => JsonSerializer.Deserialize<Easing>("""{"X2":2}"""));
    }
}
