using Rasm.Editing;

namespace Rasm.Skia.Layout;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Tracks(params Seq<Sizing> Sizes) {
    public bool AutoFill { get; init; }
    public Option<Key> Shared { get; init; }
}
