using Rasm.Imaging;
using Rasm.Metal.Textures;

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PipelineFiles {
    public Option<string> Folder { get; init; }

    public Option<string> Shipped { get; init; }

    public Option<string> Script { get; init; }

    public unsafe scheduling_opening Opening(Func<string, nint> pin, TexturePool? textures = null)
        => new() {
            archives = (sbyte*)Folder.Map(pin).IfNone(0),
            shipped = (sbyte*)Shipped.Map(pin).IfNone(0),
            script = (sbyte*)Script.Map(pin).IfNone(0),
            memory = textures?.NativeRoom ?? default,
        };
}
