using Rasm.UI.Layout;

namespace Rasm.UI.Interfaces;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Arrangement {
    public sealed record Form : Arrangement;

    public sealed record Line : Arrangement;

    public sealed record Icons : Arrangement;

    public sealed record List : Arrangement;

    public sealed record Outline : Arrangement;

    public sealed record Table : Arrangement;

    public sealed record Frames : Arrangement {
        public Sizing Height { get; init; } = Sizing.Content;
    }

    public sealed record Gallery : Arrangement {
        public Sizing Tile { get; init; } = Sizing.Content;
    }

    public sealed record Tabs : Arrangement;
}
