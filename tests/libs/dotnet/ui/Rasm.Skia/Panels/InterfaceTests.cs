using Rasm.Skia.Panels;
using Xunit;

namespace Rasm.Skia.Tests.Panels;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class InterfaceTests {
    [Fact]
    public void PrintingAValidInterfaceIncludesItsToolWithoutRepeatingValidation() {
        Interface<int> declared = new(new Tool<int>("Exposure"));

        Assert.Contains("Exposure", declared.ToString(), StringComparison.Ordinal);
    }
}
