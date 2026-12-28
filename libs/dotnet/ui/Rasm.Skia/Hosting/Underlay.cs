using System.ComponentModel;
using Rasm.Editing;
using Rasm.Skia.Media;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A view of the application that panes float over, by its native handle. Its areas are in its own points from the top left corner")]
public sealed record CoveredView(Key Key, nint View) {
    public Option<SKRect> Part { get; init; }
    public Seq<SKRect> Occupied { get; init; }
    public Seq<SKRect> Subjects { get; init; }
}

[Description("Light and dark below the panes over a view, and the picture there, in the points of that view. It owns the picture")]
public sealed class Underlay(Option<ToneField> tones = default, Option<(ImageSource Source, SKRect Frame)> picture = default) : IDisposable {
    private Option<(PaintDevice Device, SKImage Image)> _opened;

    public Option<ToneField> Tones { get; } = tones;

    public bool Pictured => picture.IsSome;

    [Description("The tones on the stage, where the view stands at this point")]
    public Option<ToneField> TonesFrom(SKPoint view)
        => Tones.Map(field => field is ToneField.Grid grid ? grid with { Bounds = SKRect.Create(grid.Bounds.Location + view, grid.Bounds.Size) } : field);

    [Description("The picture that glass and blur of a pane sample, where the view stands at this point of the stage")]
    public Option<(SKImage Picture, SKRect Frame)> Behind(PresentedPane pane, SKPoint view, PaintDevice device) {
        SKRect clip = pane.LocalClip;
        return from held in picture
               let frame = SKRect.Create(pane.Local(held.Frame.Location + view), held.Frame.Size)
               where pane.Backdrops.Exists(shape => shape.Sampling(clip).Exists(frame.IntersectsWith))
               from image in _opened.Filter(opened => opened.Device == device).Map(static opened => opened.Image) || held.Source switch {
                   ImageSource.Still still => Some(still.Image),
                   ImageSource.Backed backed => Opened(device, backed.Open(device).ToOption()),
                   ImageSource.Encoded encoded => Opened(device, Optional(SKImage.FromEncodedData(encoded.Data))),
               }
               select (image, frame);
    }

    private Option<SKImage> Opened(PaintDevice device, Option<SKImage> image) {
        Closed();
        _opened = image.Map(opened => (device, opened));
        return image;
    }

    private void Closed() {
        _opened.Iter(static held => held.Image.Dispose());
        _opened = None;
    }

    public void Dispose() {
        Closed();
        picture.Iter(static held => held.Source.Dispose());
    }
}
