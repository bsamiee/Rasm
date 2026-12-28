using System.Globalization;
using Rasm.Skia.Input;
using Xunit;

namespace Rasm.Skia.Tests.Input;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class InputActionTests {
    [Theory]
    [InlineData("fa")]
    [InlineData("ar")]
    public void EveryActIsSpokenInTheLanguageOfTheInterface(string language)
        => Assert.All(InputAction.Items, act => Assert.DoesNotContain(act.Label(CultureInfo.GetCultureInfo(language)), char.IsAsciiLetter));
}
