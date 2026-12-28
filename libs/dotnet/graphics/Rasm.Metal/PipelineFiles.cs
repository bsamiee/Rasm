using System.ComponentModel;

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Where a native library keeps compiled pipelines, so that the first use of a kernel need not wait for the compiler")]
public sealed record PipelineFiles {
    [Description("Folder the library keeps what it compiles in. Without one it compiles again in each run")]
    public Option<string> Folder { get; init; }

    [Description("File a product ships, compiled ahead by metal-tt. The library looks there first and never writes it")]
    public Option<string> Shipped { get; init; }

    [Description("File that takes the script metal-tt compiles such a file from, while the pictures that need it are drawn. No stored pipeline is read meanwhile, so the script names every one")]
    public Option<string> Script { get; init; }
}
