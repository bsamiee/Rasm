using Rasm.Skia.Media;
using SkiaSharp;

namespace Rasm.Skia.Controls.Images;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record ItemPicture {
    public sealed record Still(ImageSource Source) : ItemPicture;

    public sealed record Drawn(View View) : ItemPicture {
        public Option<SKSize> Footprint { get; init; }
        public FootprintPolicy FootprintPolicy { get; init; } = FootprintPolicy.Default;
    }

    public sealed record Live(object Identity, Func<SKSizeI, IO<ImageSource>> Render) : ItemPicture {
        public static Live Of(object identity, Func<SKSizeI, IO<SKImage>> render) => new(identity, size => render(size).Map(static image => (ImageSource)new ImageSource.Still(image)));
    }
}
