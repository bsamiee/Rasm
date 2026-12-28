using System.Text.Json;
using System.Text.Json.Nodes;
using Rasm.Editing.Properties;
using Rasm.Skia.Figures;
using Rasm.Skia.Media;
using Xunit;

namespace Rasm.Skia.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SavedValueTests {
    [Fact]
    public void ASavedValueReopensThroughItsDeclaredFactoryAndOneOutsideItsDomainIsRefused() {
        Reopened(AxisRange.Validated(5f, -2f).ThrowIfFail(), nameof(AxisRange.To), 5f);
        Reopened(FiveNumberSummary.Validated(-1f, 2f, 3f, 5f, 8f).ThrowIfFail(), nameof(FiveNumberSummary.Maximum), 4f);
        Reopened(IconGrid.Validated(14f, 1.5f).ThrowIfFail(), nameof(IconGrid.Size), 0f);
        Reopened(Corners.Validated(0f, 2f, 4f, 8f).ThrowIfFail(), nameof(Corners.TopLeft), -1f);

        static void Reopened<T>(T value, string changed, float outside) where T : notnull {
            JsonObject json = Assert.IsType<JsonObject>(JsonSerializer.SerializeToNode(value));

            Assert.True(json.ContainsKey(changed));
            Assert.Equal(value, json.Deserialize<T>());
            Assert.Equal(value, StateShape.Of<T>().Built<T>(member => member.Held(value)).ThrowIfFail());

            json[changed] = outside;
            _ = Assert.Throws<JsonException>(() => json.Deserialize<T>());
        }
    }
}
