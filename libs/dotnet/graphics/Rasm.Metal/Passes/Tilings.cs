using System.Drawing;
using AppKit;
using CoreGraphics;
using Foundation;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Media;
using Rasm.Imaging.Painting;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GlyphFonts {
    public static Seq<string> Installed {
        get {
            using NSAutoreleasePool pool = new();
            return toSeq(NSFontManager.SharedFontManager.AvailableFonts.Distinct(StringComparer.Ordinal).Order(StringComparer.CurrentCulture)).Strict();
        }
    }

    internal static Fin<NSFont> Open(Option<string> font, NFloat size)
        => font.Match(
            Some: name => Optional(NSFont.FromFontName(name, size)).ToFin(Fault.Of(MetalReason.Missing, name)),
            None: () => Optional(NSFont.MonospacedSystemFont(size, NSFontWeight.Regular)).ToFin(Fault.Of(MetalReason.Missing, nameof(NSFont.MonospacedSystemFont))));

    // --- [SHEETS]

    internal static IO<Unit> Drawn(CommandScope scope, Tiling.Glyphs field, MPSImage destination)
        => IO.lift(() => Sheet(field)).Bind(sheet => scope.Drawn(Picture.Of(sheet), destination));

    private static Fin<PixelFrame> Sheet(Tiling.Glyphs field)
        => from space in Optional(CGColorSpace.CreateWithName(CGColorSpaceNames.ExtendedLinearSrgb)).ToFin(Fault.Of(ImagingReason.Unsupported, nameof(CGColorSpaceNames.ExtendedLinearSrgb)))
           from fonts in field.Fonts.IsEmpty ? Open(None, field.Side).Map(static font => Seq(font)) : field.Fonts.TraverseM(font => Open(font, field.Side)).As()
           from sheet in Try.lift(() => new PixelFrame(default, field.Extent, field.Extent, new PixelContent.Values(), block => Fill(field, fonts.Strict(), space, block))).Run()
           select sheet;

    private static unsafe void Fill(Tiling.Glyphs field, Seq<NSFont> fonts, CGColorSpace space, Span<float> block) {
        using NSAutoreleasePool pool = new();
        using CGColorSpace colors = space;
        int side = field.Side;
        int rows = field.Extent.Height / side;
        Seq<(Point Cell, NSAttributedString Text)> ink = toSeq(fonts.Bind(font => field.Elements.Map(text => (Font: font, Text: text))).Index())
            .Filter(static held => !string.IsNullOrWhiteSpace(held.Item.Text)).Map(held => (
                new Point(held.Index % field.Columns, rows - 1 - held.Index / field.Columns),
                new NSAttributedString(held.Item.Text, new NSStringAttributes { Font = held.Item.Font, ForegroundColor = NSColor.White }))).Strict();
        double scale = side / ink.Map(static held => held.Text.GetSize()).Fold(1d, static (most, size) => double.Max(most, double.Max(size.Width, size.Height)));
        block.Clear();
        fixed (float* texels = block) {
            using CGBitmapContext context = new(
                (nint)texels, field.Extent.Width, field.Extent.Height, 8 * sizeof(float), 4 * sizeof(float) * field.Extent.Width, colors,
                CGBitmapFlags.PremultipliedLast | CGBitmapFlags.FloatComponents | CGBitmapFlags.ByteOrder32Little);
            NSGraphicsContext.GlobalSaveGraphicsState();
            NSGraphicsContext.CurrentContext = NSGraphicsContext.FromCGContext(context, initialFlippedState: false);
            ignore(ink.Iter(held => {
                CGSize size = held.Text.GetSize();
                context.SaveState();
                context.ClipToRect(new CGRect(held.Cell.X * side, held.Cell.Y * side, side, side));
                context.TranslateCTM((NFloat)(held.Cell.X * side + Margin(size.Width)), (NFloat)(held.Cell.Y * side + Margin(size.Height)));
                context.ScaleCTM((NFloat)scale, (NFloat)scale);
                held.Text.DrawAtPoint(CGPoint.Empty);
                context.RestoreState();
            }));
            NSGraphicsContext.GlobalRestoreGraphicsState();
        }
        ignore(fonts.Iter(static font => font.Dispose()));

        double Margin(double length) => double.Round((side - scale * length) / 2d, MidpointRounding.ToEven);
    }
}

internal static class Tilings {
    internal static Fin<Work> Encode(Tiling field, PixelExtent extent)
        => field switch {
            Tiling.Laid laid => Work.Draw(laid, extent, Laid, stable: laid.Lead.Motion.IsNone),
            Tiling.Typeset page => Proportion(page).Map(aspect => Work.Draw((Field: page, Sheet: (Picture)new Picture.Generated(page.Sheet.Extent, page.Sheet), Aspect: aspect), extent, Typeset, stable: page.Lead.Motion.IsNone)),
            Tiling.Glyphs glyphs => Fault.Unless(extent == glyphs.Extent, MetalReason.Mismatch, (extent, glyphs.Extent)).Map(_ => Work.Draw(glyphs, glyphs.Extent, GlyphFonts.Drawn)),
        };

    private static IO<Unit> Laid(CommandScope scope, Tiling.Laid laid, MPSImage shown)
        => scope.Record(nameof(Planners.imaging_mosaic_plan),
            _ => laid.Mosaic.Parameters(working: laid.Working, cuts_seed: laid.Cuts.Parameters(), setting_seed: laid.Faces.Parameters(),
                course_interval: laid.Lead.Moved.Seconds, course_motion: laid.Lead.Moved.Field, texels: (laid.Drawing.Map(static held => held.Extent) || laid.Points.Map(static held => held.Extent))
                    .Map(static extent => new metal_grid_origin { x = (uint)extent.Width, y = (uint)extent.Height }).IfNone(default(metal_grid_origin)),
                numbers: laid.Drawing.Map(static held => held.Greatest).IfNone(0u), origin: default, whole: default), (imaging_mosaic_role.shown, shown), [
                    (imaging_mosaic_role.picture, laid.Input), (imaging_mosaic_role.detail, laid.Detail),
                    (imaging_mosaic_role.drawing, laid.Drawing.Map(static held => held.Regions)), (imaging_mosaic_role.distances, laid.Drawing.Bind(static held => held.Distances)),
                    (imaging_mosaic_role.points, laid.Points.Map(static held => held.Places)), (imaging_mosaic_role.glasses, laid.Glasses), (imaging_mosaic_role.borders, laid.Borders),
                    .. laid.Lead.Guides.Map(static guide => (imaging_mosaic_role.guides + (uint)guide.Kind, guide.Source)),
                ], keeps: laid.Lead.Motion.IsSome);

    private static IO<Unit> Typeset(CommandScope scope, (Tiling.Typeset Field, Picture Sheet, float Aspect) state, MPSImage shown) {
        Tiling.Typeset page = state.Field;
        return scope.Record(nameof(Planners.imaging_glyph_plan),
            _ => page.Page.Parameters(working: page.Working, luminance: page.Working.Luminance, side: (uint)page.Sheet.Side, count: (uint)page.Sheet.Count,
                weights: page.Letters.IsSome ? (uint)page.Sheet.Weights : 1u, letters: page.Letters.Map(static held => (uint)held.Count).IfNone(0u), texels: default,
                seed: page.Seed.Parameters(), origin: default, whole: default, course_interval: page.Lead.Moved.Seconds, course_motion: page.Lead.Moved.Field) with { aspect = state.Aspect }, (imaging_glyph_role.shown, shown), [
                    (imaging_glyph_role.picture, page.Input), (imaging_glyph_role.sheet, state.Sheet), (imaging_glyph_role.detail, page.Detail),
                    (imaging_glyph_role.text, page.Letters.Map(static held => held.Places)),
                    .. page.Lead.Guides.Map(static guide => (imaging_glyph_role.guides + (uint)guide.Kind, guide.Source)),
                ], keeps: page.Lead.Motion.IsSome);
    }

    private static Fin<float> Proportion(Tiling.Typeset page)
        => page.Page.FontSpacing
            ? GlyphFonts.Open(page.Sheet.Fonts.Head, 1).Map(static font => {
                using AppKit.NSFont face = font;
                return (float)(face.MaximumAdvancement.Width / (face.Ascender - face.Descender + face.Leading));
            })
            : page.Page.Aspect;
}
