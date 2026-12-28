using Rasm.Editing.Fields;
using Rasm.Skia.Media;
using SkiaSharp;

namespace Rasm.Skia.Controls.Images;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record ItemPicture {
    public sealed record Loaded(Content<ImageSource> Content) : ItemPicture;

    public sealed record Drawn(View View) : ItemPicture {
        public Option<SKSize> Footprint { get; init; }
        public FootprintPolicy FootprintPolicy { get; init; } = FootprintPolicy.Default;
    }

    public sealed record Live(object Identity, Func<SKSizeI, IO<ImageSource>> Render) : ItemPicture {
        public Option<object> Family { get; init; }
        public Option<Fin<ImageSource>> Arrived { get; init; }

        public Live(object identity, Func<SKSizeI, IO<SKImage>> render)
            : this(identity, size => render(size).Map(static image => (ImageSource)new ImageSource.Still(image))) { }
    }

    public Option<SKSizeI> Size
        => this switch {
            Loaded loaded => loaded.Content.Current.Map(static source => source.Info.Size),
            Drawn drawn => drawn.Footprint.Map(static footprint => footprint.ToSizeI()).Filter(static size => size is { Width: > 0, Height: > 0 }),
            Live => None,
        };

    public static implicit operator ItemPicture(ImageSource source) => new Loaded(new Content<ImageSource>.Ready(source));

    public static implicit operator ItemPicture(Content<ImageSource> content) => new Loaded(content);
}
