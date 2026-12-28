namespace Rasm.Imaging.Pixels;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record ImageSource {
    public sealed record Frame(PixelFrame Data) : ImageSource;

    public sealed record File(string Path, Option<string> Layer = default) : ImageSource {
        public Option<PixelContent> Content { get; init; }
    }

    public sealed record Held(IGpuResource Resource, PixelContent Content) : ImageSource;
}
