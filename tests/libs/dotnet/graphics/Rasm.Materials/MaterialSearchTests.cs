using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;
using Xunit;

namespace Rasm.Materials.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialSearchTests {
    private static readonly Unicolour s_mortar = new(ColourSpace.Oklab, 0.6d, 0d, 0d);
    private static readonly Unicolour s_blue = new(ColourSpace.Oklab, 0.5d, -0.03d, -0.15d);

    // --- [FIXTURES]

    private static MaterialCandidate Wall(string id, Option<Unicolour> clay)
        => new MaterialCandidate.Own(id, id) { Appearance = clay.Map(static color => Appearance.Of(Mix(color))) };

    private static Palette Mix(Unicolour clay) => Palette.Of([(clay, 0.75d), (s_mortar, 0.25d)]).ThrowIfFail();

    private static Unicolour Ochre(double grayer) => new(ColourSpace.Oklab, Xkcd.Ochre.Oklab.L, Xkcd.Ochre.Oklab.A, Xkcd.Ochre.Oklab.B - grayer);

    private static Func<string, Fin<MaterialAnswers>> Words(int count, params Seq<(string Word, Seq<int> Found, MaterialFact Fact)> known)
        => text => {
            Seq<(string Word, Seq<int> Found, MaterialFact Fact)> asked = toSeq(text.Split(' ', StringSplitOptions.RemoveEmptyEntries))
                .Map(word => known.Find(row => string.Equals(row.Word, word, StringComparison.Ordinal)).IfNone((word, [], MaterialFact.Name))).Strict();
            return new MaterialAnswers(asked.Map(row => row.Found.IsEmpty ? 0d : double.Log(1d + (double)count / row.Found.Count)).Strict(),
                toHashMap(toSeq(Range(0, count)).Filter(index => asked.Exists(row => row.Found.Exists(found => found == index))).Map(index => (index, (
                    Design: asked.Exists(row => row.Fact is MaterialFact.Layer && row.Found.Exists(found => found == index)) ? Some($"laid {index}") : None,
                    Words: asked.Map(row => row.Found.Exists(found => found == index)
                        ? Some(new MaterialAnswer(new MaterialClue.Told(row.Fact, row.Word, ""), 1d)) : None).Strict())))));
        };

    // --- [RANKING]

    [Fact]
    public void AFlemishBondInOchreClayComesInOneOrderTypedAndByThePaletteOfAPhoto() {
        Seq<int> shades = toSeq(Range(0, 12)).Map(static at => at * 7 % 12).Strict();
        Seq<MaterialCandidate> walls = shades.Map(static shade => Wall($"flemish {shade}", Ochre(0.006d * shade)))
            + Seq(Wall("flemish blue", s_blue), Wall("running", Ochre(0d)), Wall("weave", Ochre(0d))).Strict();
        Func<string, Fin<MaterialAnswers>> words = Words(walls.Count,
            ("flemish", toSeq(Range(0, 13)).Strict(), MaterialFact.Look), ("bond", toSeq(Range(0, 14)).Strict(), MaterialFact.Look), ("clay", toSeq(Range(0, 14)).Strict(), MaterialFact.Control));
        AppearanceSearch daylight = AppearanceSearch.Default with { Stops = 0f, Tint = 0f };

        Seq<MaterialMatch> typed = new MaterialSearch { Words = "flemish bond in ochre clay", Likeness = daylight }.Rank(walls, words).ThrowIfFail();
        Seq<MaterialMatch> photo = new MaterialSearch { Words = "flemish bond in clay", Look = Some(Appearance.Of(Mix(Ochre(-0.005d)))), Likeness = daylight }.Rank(walls, words).ThrowIfFail();

        Seq<string> expected = toSeq(Range(0, 12)).Map(static shade => $"flemish {shade}").Strict();
        Assert.Equal(expected, typed.Map(static match => match.Material.Title));
        Assert.Equal(expected.Add("flemish blue"), photo.Map(static match => match.Material.Title));
        Assert.Contains(typed[0].Why, static clue => clue is MaterialClue.Colored { Words: ["ochre"] });
        Assert.All(typed, static match => Assert.Empty(match.Missed));
    }

    [Fact]
    public void AWordThatNamesAColorLeavesAMaterialOfThatColorBareAndLaysTheFinishOnAnother() {
        Seq<MaterialCandidate> plates = [Wall("plate", s_mortar), Wall("weathered", Xkcd.Rust)];
        Func<string, Fin<MaterialAnswers>> words = Words(plates.Count, ("steel", [0, 1], MaterialFact.Name), ("rust", [0, 1], MaterialFact.Layer));

        Seq<MaterialMatch> found = new MaterialSearch { Words = "rust steel" }.Rank(plates, words).ThrowIfFail();

        Assert.Equal([("plate", Some("laid 0")), ("weathered", None)], found.Map(static match => (match.Material.Title, match.Design)).OrderBy(static match => match.Title, StringComparer.Ordinal));
    }

    [Fact]
    public void WhereNothingAnswersEveryWordTheClosestComeAndSayWhatTheyMiss() {
        Seq<MaterialCandidate> materials = [Wall("limewash", None), Wall("walnut", None), Wall("felt", None)];
        Func<string, Fin<MaterialAnswers>> words = Words(materials.Count, ("limewash", [0], MaterialFact.Name), ("walnut", [1], MaterialFact.Name));

        Seq<MaterialMatch> found = new MaterialSearch { Words = "limewash walnut" }.Rank(materials, words).ThrowIfFail();

        Assert.Equal([("limewash", "walnut"), ("walnut", "limewash")], found.Map(static match => (match.Material.Title, string.Join(' ', match.Missed))));
    }

    [Fact]
    public void AFinishThatIsNotOfferedLeavesTheClosestBodyInTheList() {
        Seq<MaterialCandidate> materials = [Wall("oak", None), Wall("lacquer", None)];
        Func<string, Fin<MaterialAnswers>> words = Words(materials.Count,
            ("oak", [0], MaterialFact.Name), ("lacquer", [1], MaterialFact.Name), ("gloss", [1], MaterialFact.Control));
        MaterialSearch search = new() { Words = "oak lacquer gloss" };

        Assert.Equal(["lacquer"], search.Rank(materials, words).ThrowIfFail().Map(static match => match.Material.Title));
        Assert.Equal([("oak", "lacquer gloss")], search.Rank(materials, words, static material => material.Title is "oak").ThrowIfFail()
            .Map(static match => (match.Material.Title, string.Join(' ', match.Missed))));
    }

    [Fact]
    public void AMaterialNobodyHasMeasuredFollowsThoseAPhotoCanBeComparedWith() {
        Seq<MaterialCandidate> walls = [Wall("unknown", None), Wall("far", s_blue), Wall("near", Ochre(0d))];

        Seq<MaterialMatch> found = new MaterialSearch { Look = Some(Appearance.Of(Mix(Ochre(0d)))) }.Rank(walls, Words(walls.Count)).ThrowIfFail();

        Assert.Equal(["near", "far", "unknown"], found.Map(static match => match.Material.Title));
        Assert.Empty(found[2].Why);
    }
}
