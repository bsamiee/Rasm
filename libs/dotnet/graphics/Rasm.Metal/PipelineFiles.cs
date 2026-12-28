
namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PipelineFiles {
    public Option<string> Folder { get; init; }

    public Option<string> Shipped { get; init; }

    public Option<string> Script { get; init; }
}
