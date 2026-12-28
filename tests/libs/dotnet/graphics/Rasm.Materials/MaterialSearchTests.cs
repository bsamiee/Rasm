using Xunit;

namespace Rasm.Materials.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialSearchTests {
    [Fact]
    public void AFinishThatIsNotOfferedLeavesTheClosestBodyInTheList() {
        Seq<ListedMaterial> materials = [new("oak", "oak"), new("lacquer", "lacquer")];
        MaterialSearch search = new() { Words = "oak lacquer gloss" };

        Assert.Equal(["lacquer"], search.Rank(materials, Answered).ThrowIfFail().Map(static match => match.Material.Title));
        Assert.Equal([("oak", "lacquer gloss")], search.Rank(materials, Answered, static material => material.Title is "oak").ThrowIfFail()
            .Map(static match => (match.Material.Title, string.Join(' ', match.Missed))));
    }

    private static Fin<MaterialAnswers> Answered(string text) {
        Seq<string> asked = toSeq(text.Split(' ')).Strict();
        return new MaterialAnswers(asked.Map(static _ => double.Log(3d)).Strict(), HashMap((0, Told("oak")), (1, Told("lacquer", "gloss"))));

        MaterialReading Told(params Seq<string> known)
            => new(None, asked.Map(word => known.Exists(told => string.Equals(told, word, StringComparison.Ordinal)) ? Some(new MaterialAnswer(new MaterialClue.Told(MaterialAnswerKind.Name, word, ""), 1d)) : None).Strict());
    }
}
