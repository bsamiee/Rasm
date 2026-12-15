using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Effects;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed record EffectFiles(FileCache<PixelFrame> Images, FileCache<ColorTransform> Luts) {
    public static EffectFiles Create(int capacity = 16, Option<Func<string, IO<PixelFrame>>> image = default)
        => new(new FileCache<PixelFrame>(image.IfNone(static path => ImageFile.Read(path)), capacity), new FileCache<ColorTransform>(LutFormat.Read, capacity));
}
