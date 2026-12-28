using Xunit;

namespace Rasm.Masonry.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ArchNameTests {
    [Theory]
    [InlineData("Kashani's second", 0.598685, 1.650644)]
    [InlineData("Kashani's third", 0.638, 1.712)]
    [InlineData("Kashani's fourth", 0.645, 1.757)]
    public void AnArchOfKashaniHasTheCrownAndTheSoffitHisTableOf1427Gives(string name, double crown, double soffit) {
        ArchProfile profile = ArchShape.Of(name).ThrowIfFail().Profile;
        Assert.Equal(crown, profile.Rise, 1e-3);
        Assert.Equal(soffit, 2d * profile.Line.Length, 1e-3);
    }

    [Theory]
    [InlineData("شبدری کند", 2009)]
    [InlineData("Persian arch", 2012)]
    public void ANameSeveralArchesShareFindsTheOneWithTheBestAndOldestSourceFirst(string name, int year) {
        Seq<(ArchName Name, ArchShape Shape)> found = ArchName.Search(name);
        Assert.True(found.Map(static row => row.Shape.Rise).Distinct().Count > 1);
        Assert.Equal(year, found.Head.Bind(static row => row.Name.Source).ToFin().ThrowIfFail().Year);
    }

    [Theory]
    [InlineData("  ")]
    [InlineData(" - \u200c")]
    public void TextWithoutALetterFindsNoArch(string text) => Assert.Empty(ArchName.Search(text));
}
