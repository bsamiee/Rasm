using Rasm.Editing;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CoveredView(Key Key, nint View) {
    public Option<SKRect> Part { get; init; }
    public Seq<SKRect> Occupied { get; init; }
    public Seq<SKRect> Subjects { get; init; }
}

public sealed class Underlay(Option<ToneField> tones = default, Option<(ImageSource Source, SKRect Frame)> picture = default) : IDisposable {
    public Option<ToneField> Tones { get; } = tones;

    public bool Pictured => picture.IsSome;

    public Option<ToneField> TonesFrom(SKPoint view)
        => Tones.Map(field => field is ToneField.Grid grid ? grid with { Bounds = SKRect.Create(grid.Bounds.Location + view, grid.Bounds.Size) } : field);

    public Option<(ImageSource Source, SKRect Frame)> Behind(PresentedPane pane, SKPoint view) {
        SKRect clip = pane.LocalClip;
        return from held in picture
               let frame = SKRect.Create(pane.Local(held.Frame.Location + view), held.Frame.Size)
               where pane.Backdrops.Exists(shape => shape.Sampling(clip).Exists(frame.IntersectsWith))
               select (held.Source, frame);
    }

    public void Dispose() => picture.Iter(static held => held.Source.Dispose());
}
