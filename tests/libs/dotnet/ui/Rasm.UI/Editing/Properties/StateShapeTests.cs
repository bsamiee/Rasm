using Rasm.UI.Editing.Properties;
using Xunit;

namespace Rasm.UI.Tests.Editing.Properties;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed class PageMargins {
    public int Left { get; } = 12;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class StateShapeTests {
    [Fact]
    public void EnablingAnOptionalRecordUsesItsParameterlessConstructorDefaults() {
        StateShape.Maybe optional = Assert.IsType<StateShape.Maybe>(StateShape.Of<Option<PageMargins>>());

        Assert.Equal(new PageMargins().Left, Assert.IsType<PageMargins>(Assert.Single(optional.Instance.ToSeq())).Left);
    }
}
