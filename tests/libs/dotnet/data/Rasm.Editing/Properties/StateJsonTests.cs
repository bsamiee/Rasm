using System.ComponentModel.DataAnnotations;
using System.Text.Json;
using System.Text.Json.Nodes;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Xunit;

namespace Rasm.Editing.Tests.Properties;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed record Shading([property: Range(0d, 1d)] double Depth = 0.5d, int Grain = 4);

internal sealed record Printing([property: Range(0d, 2d)] double Contrast = 1d, string Paper = "cotton") {
    public Shading Shading { get; init; } = new();
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class StateJsonTests {
    [Fact]
    public void AFileOfAnotherVersionKeepsEachSettingItStatesAndNamesTheOnesItCannotUse() {
        JsonSerializerOptions options = JsonSerializerOptions.Default.WithCases();
        JsonObject stored = Assert.IsType<JsonObject>(JsonNode.Parse("""{ "Contrast": 7, "Paper": "vellum", "#/Shading/Depth": 0.25, "Gloss": true }"""));

        (Printing state, Seq<(Key Setting, Error Reason)> refused, JsonObject unknown) = options.Restored(stored, new Printing());

        Assert.Equal(new Printing(1d, "vellum") { Shading = new(0.25d) }, state);
        Assert.Equal<Key>([new Key.Named(nameof(Printing.Contrast))], refused.Map(static row => row.Setting));
        Assert.Equal("Gloss", Assert.Single(unknown).Key);

        (Printing reopened, refused, unknown) = options.Restored(options.Stored(state, unknown), new Printing());
        Assert.Equal(state, reopened);
        Assert.Empty(refused);
        Assert.Equal("Gloss", Assert.Single(unknown).Key);
    }
}
