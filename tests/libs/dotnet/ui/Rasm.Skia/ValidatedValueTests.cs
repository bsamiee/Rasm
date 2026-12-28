using System.Text.Json;
using System.Text.Json.Nodes;
using Rasm.Editing.Properties;
using Rasm.Skia.Figures;
using Rasm.Skia.Media;
using Rasm.Testing;
using Xunit;

namespace Rasm.Skia.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ValidatedValueTests {
    [Fact]
    public void ValidatedValuesRoundTripThroughJsonAndTheirDeclaredFactories() {
        RoundTrip(IconGrid.Validated(14f, 1.5f).ThrowIfFail());
        RoundTrip(Corners.Validated(0f, 2f, 4f, 8f).ThrowIfFail());
        RoundTrip(AxisRange.Validated(5f, -2f).ThrowIfFail());
        RoundTrip(FiveNumberSummary.Validated(-1f, 2f, 3f, 5f, 8f).ThrowIfFail());

        static void RoundTrip<T>(T value) where T : notnull {
            Assert.Equal(value, JsonSerializer.Deserialize<T>(JsonSerializer.SerializeToUtf8Bytes(value)));
            Assert.Equal(value, StateShape.Of<T>().Built<T>(member => member.Held(value)).ThrowIfFail());
        }
    }

    [Fact]
    public void JsonRejectsValuesOutsideTheDeclaredDomain() {
        Rejected(IconGrid.Lucide, nameof(IconGrid.Size), 0f);
        Rejected(Corners.Validated(0f, 2f, 4f, 8f).ThrowIfFail(), nameof(Corners.TopLeft), -1f);
        Rejected(AxisRange.Unit, nameof(AxisRange.To), AxisRange.Unit.From);
        Rejected(FiveNumberSummary.Validated(-1f, 2f, 3f, 5f, 8f).ThrowIfFail(), nameof(FiveNumberSummary.Maximum), 4f);

        static void Rejected<T, TValue>(T valid, string member, TValue value) where T : notnull {
            JsonObject json = Assert.IsType<JsonObject>(JsonSerializer.SerializeToNode(valid));
            Assert.True(json.ContainsKey(member));
            Assert.Equal(valid, json.Deserialize<T>());
            json[member] = JsonSerializer.SerializeToNode(value);
            _ = Assert.Throws<JsonException>(() => json.Deserialize<T>());
        }
    }
}
