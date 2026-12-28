using Rasm.Editing;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CoveredView(Key Key, nint View) {
    public Option<SKRect> Part { get; init; }
    public Seq<SKRect> Occupied { get; init; }
    public Seq<SKRect> Subjects { get; init; }
}

public sealed record Underlay {
    public Option<ToneField> Tones { get; init; }
    public Option<(ImageSource Source, SKRect Frame)> Picture { get; init; }
}

public sealed class HeldUnderlay(Underlay underlay) : IDisposable {
    private readonly Option<(ImageSource Source, SKRect Frame)> _held = underlay.Picture.Bind(static held => held.Source.Retain().Map(source => (source, held.Frame)));
    private Option<(PaintDevice Device, SKImage Image)> _opened;

    public Option<ToneField> Tones { get; } = underlay.Tones;

    public bool Pictured => _held.IsSome;

    public Option<ToneField> TonesFrom(SKPoint view)
        => Tones.Map(field => field is ToneField.Grid grid ? grid with { Bounds = SKRect.Create(grid.Bounds.Location + view, grid.Bounds.Size) } : field);

    public Option<(SKImage Picture, SKRect Frame)> Behind(PresentedPane pane, SKPoint view, PaintDevice device) {
        SKRect clip = SKRect.Create(pane.Local(pane.Clip.Location), pane.Clip.Size);
        return from held in _held
               let frame = SKRect.Create(pane.Local(held.Frame.Location + view), held.Frame.Size)
               where pane.Backdrops.Exists(shape => shape.Sampling(clip).Exists(frame.IntersectsWith))
               from image in Image(held.Source, device)
               select (image, frame);
    }

    private Option<SKImage> Image(ImageSource source, PaintDevice device)
        => source is ImageSource.Still still ? Some(still.Image)
            : _opened.Filter(opened => opened.Device == device).Map(static opened => opened.Image) || Opened(source, device);

    private Option<SKImage> Opened(ImageSource source, PaintDevice device) {
        Closed();
        Option<SKImage> image = source switch {
            ImageSource.Backed backed => backed.Open(device).ToOption(),
            ImageSource.Encoded encoded => Optional(SKImage.FromEncodedData(encoded.Data)),
            ImageSource.Still still => still.Image,
        };
        _opened = image.Map(opened => (device, opened));
        return image;
    }

    private void Closed() {
        _opened.Iter(static held => held.Image.Dispose());
        _opened = None;
    }

    public void Dispose() {
        Closed();
        _held.Iter(static held => held.Source.Dispose());
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PaneSampling {
    extension(PresentedPane pane) {
        public bool Samples => pane.Backdrops.Exists(static shape => shape.Backdrop is Backdrop.Blur or Backdrop.Glass);
    }
}
