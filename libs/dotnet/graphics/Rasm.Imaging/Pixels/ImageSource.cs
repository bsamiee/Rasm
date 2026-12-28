using System.ComponentModel;

namespace Rasm.Imaging.Pixels;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record ImageSource {
    public sealed record Frame(PixelFrame Data) : ImageSource;

    public sealed record File(string Path, Option<string> Layer = default) : ImageSource {
        public Option<PixelContent> Content { get; init; }
    }

    public sealed record Held(IGpuResource Resource, PixelContent Content) : ImageSource;

    [Description("Pixels known by a key and read once a picture of them is drawn. Equal keys hold equal pixels")]
    public sealed record Deferred(UInt128 Key, PixelContent Content, IO<PixelFrame> Read) : ImageSource;
}
