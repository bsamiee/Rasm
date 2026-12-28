using System.Drawing;
using AppKit;
using CoreGraphics;
using Foundation;
using MetalPerformanceShaders;
using Rasm.Imaging;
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
           from font in Open(field.Font, field.Side)
           from sheet in Try.lift(() => new PixelFrame(default, field.Extent, field.Extent, new PixelContent.Values(), block => Fill(field, font, space, block))).Run()
           select sheet;

    private static unsafe void Fill(Tiling.Glyphs field, NSFont nominal, CGColorSpace space, Span<float> block) {
        using NSAutoreleasePool pool = new();
        using CGColorSpace colors = space;
        using NSFont font = nominal;
        int side = field.Side;
        int rows = field.Extent.Height / side;
        Seq<(Point Cell, NSAttributedString Text)> ink = toSeq(field.Elements.Index()).Filter(static held => !string.IsNullOrWhiteSpace(held.Item)).Map(held => (
            new Point(held.Index % field.Columns, rows - 1 - held.Index / field.Columns),
            new NSAttributedString(held.Item, new NSStringAttributes { Font = font, ForegroundColor = NSColor.White }))).Strict();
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

        double Margin(double length) => double.Round((side - scale * length) / 2d, MidpointRounding.ToEven);
    }
}

internal static class Tilings {
    internal static Fin<Work> Encode(Tiling field, PixelExtent extent)
        => field switch {
            Tiling.Laid laid => Work.Draw((Field: laid, Extent: extent), extent, static (scope, state, shown) => Laid(scope, state.Field, state.Extent, shown).Bracket()),
            Tiling.Typeset page => Proportion(page).Map(aspect => Work.Draw((Field: page, Extent: extent, Aspect: aspect), extent,
                static (scope, state, shown) => Typeset(scope, state.Field, state.Extent, state.Aspect, shown).Bracket())),
            Tiling.Glyphs glyphs => Fault.Unless(extent == glyphs.Extent, MetalReason.Mismatch, (extent, glyphs.Extent)).Map(_ => Work.Draw(glyphs, glyphs.Extent, GlyphFonts.Drawn)),
        };

    private static IO<Unit> Laid(CommandScope scope, Tiling.Laid laid, PixelExtent extent, MPSImage shown)
        => from picture in scope.Image(laid.Input)
           from detail in laid.Detail.Traverse(scope.Image).As()
           from drawing in laid.Drawing.Traverse(held => scope.Texture(held.Regions)).As()
           from glasses in laid.Glasses.Traverse(scope.Image).As()
           from borders in laid.Borders.Traverse(scope.Image).As()
           from drawn in scope.Record(nameof(Planners.imaging_mosaic_plan),
               _ => laid.Mosaic.Parameters(working: laid.Working, cuts_seed: laid.Cuts.Parameters(), setting_seed: laid.Faces.Parameters(),
                   texels: default, numbers: laid.Drawing.Map(static held => held.Greatest).IfNone(0u), origin: default, whole: default), extent,
               ((uint)imaging_mosaic_role.shown, shown), [
                   ((uint)imaging_mosaic_role.picture, picture), ((uint)imaging_mosaic_role.detail, detail),
                   ((uint)imaging_mosaic_role.glasses, glasses), ((uint)imaging_mosaic_role.borders, borders),
               ], textures: [((uint)imaging_mosaic_role.drawing, drawing)])
           select drawn;

    private static IO<Unit> Typeset(CommandScope scope, Tiling.Typeset page, PixelExtent extent, float aspect, MPSImage shown)
        => from picture in scope.Image(page.Input)
           from sheet in scope.Image(new Picture.Generated(page.Sheet.Extent, page.Sheet))
           from drawn in scope.Record(nameof(Planners.imaging_glyph_plan),
               _ => page.Page.Parameters(working: page.Working, luminance: page.Working.Luminance, side: (uint)page.Sheet.Side, count: (uint)page.Sheet.Elements.Count,
                   seed: page.Seed.Parameters(), origin: default, whole: default) with { aspect = aspect }, extent,
               ((uint)imaging_glyph_role.shown, shown), [((uint)imaging_glyph_role.picture, picture), ((uint)imaging_glyph_role.sheet, sheet)])
           select drawn;

    private static Fin<float> Proportion(Tiling.Typeset page)
        => page.Page.FontSpacing
            ? GlyphFonts.Open(page.Sheet.Font, 1).Map(static font => {
                using AppKit.NSFont face = font;
                return (float)(face.MaximumAdvancement.Width / (face.Ascender - face.Descender + face.Leading));
            })
            : page.Page.Aspect;
}
