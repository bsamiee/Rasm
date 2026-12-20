using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using SkiaSharp;

namespace Rasm.Skia.Rendering;

internal static class Icons {
    internal static Unit Draw(SKCanvas canvas, PaintPass pass, LayoutNode layout, Icon icon, SKRect box, Func<Option<SKColorF>> color,
        Func<Shape.Icon, OutlineKey> outline, Func<SKPoint, SKPoint>? snap = null)
        => icon switch {
            Icon.Art art => pass.ArtFrame(layout, art)
                .Iter(frame => DrawArtwork(canvas, frame, box, snap, pass.Cache.Tint(pass.Resources, art, color))),
            Icon.Outlined { Shape: var shape } => (from ink in color()
                                                   from traced in Outline.Keyed(pass.Cache.Outlines, pass.Resources, outline(shape)).ToOption()
                                                   select (traced, ink))
                .Iter(held => held.traced.Draw(canvas, pass.Cache.Solid(pass.Resources, held.ink, None))),
        };

    private static void DrawArtwork(SKCanvas canvas, SKPicture picture, SKRect box, Func<SKPoint, SKPoint>? snap, Option<SKPaint> tint) {
        SKRect natural = picture.CullRect;
        SKRect fit = ImageFit.Contain.Fitted(box, natural.Size);
        SKRect target = snap is null ? fit : SKRect.Create(snap(fit.Location), fit.Size);
        using SKAutoCanvasRestore restore = new(canvas);
        canvas.Concat(ImageFit.Mapping(natural, target));
        canvas.DrawPicture(picture, tint.ValueUnsafe());
    }
}
