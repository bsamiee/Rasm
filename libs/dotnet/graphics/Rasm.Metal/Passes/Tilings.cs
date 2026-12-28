using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Painting;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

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
           from glasses in laid.Glasses.Traverse(scope.Image).As()
           from borders in laid.Borders.Traverse(scope.Image).As()
           from drawn in scope.Record(nameof(Planners.imaging_mosaic_plan),
               _ => laid.Mosaic.Parameters(working: laid.Working, cuts_seed: laid.Cuts.Parameters(), setting_seed: laid.Faces.Parameters(),
                   texels: default, numbers: 0u, origin: default, whole: default), extent,
               ((uint)imaging_mosaic_role.shown, shown), [
                   ((uint)imaging_mosaic_role.picture, picture), ((uint)imaging_mosaic_role.detail, detail),
                   ((uint)imaging_mosaic_role.glasses, glasses), ((uint)imaging_mosaic_role.borders, borders),
               ])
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
