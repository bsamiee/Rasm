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

        Fired(file, 0)["Fired"] = 7;
        JsonObject swapped = Assert.IsType<JsonObject>(s_options.Stored(read with { Courses = read.Courses.Rev() }, file));
        Assert.Equal(3, Fired(swapped, 0)["Fired"]?.GetValue<int>());
        Assert.Equal(7, Fired(swapped, 1)["Fired"]?.GetValue<int>());
        Assert.True(JsonNode.DeepEquals(file, s_options.Stored(read, swapped)));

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
    public void DollarPrefixedMapKeysKeepFuturePropertiesWhenTheirCaseIsEdited() {
        JsonObject file = Assert.IsType<JsonObject>(JsonNode.Parse("""
            { "$front": { "$type": "Glazed", "Name": "Lapis", "Fired": 3 }, "back": { "$type": "Bare" } }
            """));
        (ImmutableDictionary<string, Coat> read, Seq<(Key, Error)> refused, Seq<Key> unknown) =
            s_options.Restored<ImmutableDictionary<string, Coat>>(file).ThrowIfFail();

        Assert.Empty(refused);
        Assert.Equal(new Key.Path([new Key.Named("$front"), new Key.Named("Fired")]), Assert.Single(unknown));
        Coat.Glazed glaze = Assert.IsType<Coat.Glazed>(read["$front"]);
        Assert.Equal(new Coat.Glazed("Lapis"), glaze);
        ImmutableDictionary<string, Coat> edited = read.SetItem("$front", glaze with { Depth = 0.7d });
        JsonObject stored = Assert.IsType<JsonObject>(s_options.Stored(edited, file));
        Assert.Equal(3, stored["$front"]?["Fired"]?.GetValue<int>());
        Assert.Equal(0.7d, stored["$front"]?[nameof(Coat.Glazed.Depth)]?.GetValue<double>());
        Assert.Equal(nameof(Coat.Glazed), stored["$front"]?["$type"]?.GetValue<string>());
        Assert.False(Assert.IsType<JsonObject>(stored["back"]).ContainsKey("Fired"));

        (ImmutableDictionary<string, Coat> reopened, Seq<(Key, Error)> errors, Seq<Key> remaining) = s_options.Restored(stored, ImmutableDictionary<string, Coat>.Empty);
        Assert.Empty(errors);
        Assert.Equal(unknown, remaining);
        Assert.Equal(edited, reopened);
        JsonObject replaced = Assert.IsType<JsonObject>(s_options.Stored(reopened.SetItem("$front", new Coat.Bare()), stored));
        Assert.True(JsonNode.DeepEquals(file["back"], replaced["$front"]));
        Assert.Equal(3, stored["$front"]?["Fired"]?.GetValue<int>());
    }

    [Fact]
    public void ACaseSurvivesEveryBadValueItCanBeMadeWithout() {
        (Wall read, Seq<(Key Setting, Error Reason)> refused, _) = s_options.Restored(
            JsonNode.Parse("""{ "Coat": { "$type": "Glazed", "Name": "Lapis", "Depth": "deep", "Haze": "thick" } }"""), s_wall);

        Assert.Equal((new Coat.Glazed("Lapis"), 2), (read.Coat, refused.Count));
        Assert.Contains(refused, static row => row.Setting == new Key.Named(nameof(Coat.Glazed.Depth)).Under(new Key.Named(nameof(Wall.Coat))));
        Assert.Contains(refused, static row => row.Setting == new Key.Named(nameof(Coat.Glazed.Haze)).Under(new Key.Named(nameof(Wall.Coat))));
    }

    [Fact]
    public void AListLosesTheItemThatCannotBeMadeAndTheBadPartOfAnotherAlone() {
        (Seq<Course> read, Seq<(Key Setting, Error Reason)> refused, _) = s_options.Restored<Seq<Course>>(JsonNode.Parse("""
            [{ "Name": "Stretcher", "Height": 65 }, { "Name": "Header", "Height": "tall" }, { "Name": "Soldier", "Height": 215, "Joint": "thick" }]
            """)).ThrowIfFail();

        Assert.Equal((Seq(new Course("Stretcher", 65d), new Course("Soldier", 215d)), 2), (read, refused.Count));
        Assert.Contains(refused, static row => row.Setting == new Key.Position(1));
        Assert.Contains(refused, static row => row.Setting == new Key.Named(nameof(Course.Joint)).Under(new Key.Position(2)));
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
