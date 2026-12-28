using System.Text.Json;
using System.Text.Json.Nodes;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Wacton.Unicolour.Datasets;
using Xunit;

namespace Rasm.Editing.Tests.Properties;

// --- [FIXTURES] ------------------------------------------------------------------------

internal closed record Coat {
    internal sealed record Bare : Coat;
    internal sealed record Glazed(string Name, double Depth = 0.1d, double Haze = 0.2d) : Coat;
}

internal sealed record Course(string Name, double Height) {
    public UnitsNet.Length Joint { get; init; } = UnitsNet.Length.FromMillimeters(10);
}

internal sealed record Wall(Seq<Course> Courses) {
    public Option<HashMap<string, double>> Shares { get; init; }
    public Coat Coat { get; init; } = new Coat.Bare();
    public Option<ColorRamp> Ramp { get; init; }
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class StateJsonTests {
    private static readonly JsonSerializerOptions s_options = new JsonSerializerOptions(JsonSerializerDefaults.Strict).WithCases();
    private static readonly Wall s_wall = new([new("Stretcher", 65d), new("Header", 71d)]);

    [Fact]
    public void ANameOfAnotherVersionStaysWithTheItemThatHoldsItWhenTheListIsCutOrThatItemEdited() {
        JsonObject file = Assert.IsType<JsonObject>(s_options.Stored(s_wall));
        Fired(file, 1)["Fired"] = 3;

        (Wall read, Seq<(Key, Error)> refused, Seq<Key> unknown) = s_options.Restored(file, new Wall([]));

        Assert.Equal((s_wall, 0, 1), (read, refused.Count, unknown.Count));
        Assert.Equal(3, Fired(s_options.Stored(read with { Courses = read.Courses.Tail }, file), 0)["Fired"]?.GetValue<int>());
        Wall raised = read with { Courses = read.Courses.Map(static course => course with { Height = course.Height + 1d }).Strict() };
        Assert.Equal(3, Fired(s_options.Stored(raised, file), 1)["Fired"]?.GetValue<int>());
        Assert.False(Fired(s_options.Stored(raised, file), 0).ContainsKey("Fired"));

        static JsonObject Fired(JsonNode? held, int at) => Assert.IsType<JsonObject>(held?[nameof(Wall.Courses)]?[at]);
    }

    [Fact]
    public void AStateWithNoneToStartFromReadsPastANameOfAnotherVersion()
        => Assert.Equal(new Course("Header", 71d), s_options.Restored<Course>(JsonNode.Parse("""{ "Name": "Header", "Height": 71, "Fired": 3 }""")).ThrowIfFail().State);

    [Fact]
    public void AMapThatIsOptionalIsTakenAsItIsStored() {
        Wall start = s_wall with { Shares = Some(HashMap(("Red", 1d))) };

        Assert.Equal(Some(HashMap(("Blue", 2d))), s_options.Restored(JsonNode.Parse("""{ "Shares": { "Blue": 2 } }"""), start).State.Shares);
    }

    [Fact]
    public void ACaseSurvivesEveryBadValueItCanBeMadeWithout() {
        (Wall read, Seq<(Key, Error)> refused, _) = s_options.Restored(
            JsonNode.Parse("""{ "Coat": { "$type": "Glazed", "Name": "Lapis", "Depth": "deep", "Haze": "thick" } }"""), s_wall);

        Assert.Equal((new Coat.Glazed("Lapis"), 2), (read.Coat, refused.Count));
    }

    [Fact]
    public void AListLosesTheItemThatCannotBeMadeAndTheBadPartOfAnotherAlone() {
        (Seq<Course> read, Seq<(Key, Error)> refused, _) = s_options.Restored<Seq<Course>>(JsonNode.Parse("""
            [{ "Name": "Stretcher", "Height": 65 }, { "Name": "Header", "Height": "tall" }, { "Name": "Soldier", "Height": 215, "Joint": "thick" }]
            """)).ThrowIfFail();

        Assert.Equal((Seq(new Course("Stretcher", 65d), new Course("Soldier", 215d)), 2), (read, refused.Count));
    }

    [Fact]
    public void ALengthInAUnitNobodyReadsKeepsItsStartInPlaceOfTheBaseUnit() {
        JsonObject file = Assert.IsType<JsonObject>(s_options.Stored(new Course("Header", 71d)));
        Assert.IsType<JsonObject>(file[nameof(Course.Joint)])["Unit"] = "cubit";

        (Course read, Seq<(Key, Error)> refused, _) = s_options.Restored(file, new Course("Stretcher", 65d));

        Assert.Equal((new Course("Header", 71d), 1), (read, refused.Count));
    }

    [Fact]
    public void AColourMapIsStoredByTheNameItIsPublishedUnder() {
        Wall mapped = s_wall with { Ramp = Some<ColorRamp>(new ColorRamp.Mapped(Colourmaps.Viridis)) };

        Assert.Equal(mapped.Ramp, s_options.Restored(s_options.Stored(mapped), s_wall).State.Ramp);
    }
}
