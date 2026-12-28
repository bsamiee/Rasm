using Rasm.Imaging.Film;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests.Film;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FilmProcessTests {
    [Fact]
    public void AFilmFlashedPastItsWholeRangeCannotBeDeveloped() => Expect.FailedReason((FilmProcess.Default with { Flash = 2f }).Developed(), ImagingReason.Range);
}
