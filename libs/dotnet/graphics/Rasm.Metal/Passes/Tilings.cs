using System.Collections.Frozen;
using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using AppKit;
using CoreGraphics;
using Foundation;
using MetalPerformanceShaders;
using Rasm.Editing.Values;
using Rasm.Imaging.Shading;
using Rasm.Imaging;
using Rasm.Imaging.Media;
using Rasm.Imaging.Painting;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;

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
            Tiling.Laid laid => (laid.Whole || Some(new LaidWhole<Tiling.Laid>(laid, extent, extent, Point.Empty)).Filter(_ => !laid.Omitted.IsEmpty)).Match(
                Some: whole => Tables(whole.Work, whole.Extent, laid.Omitted).Map(tables => Parted(laid, tables, whole, extent)),
                None: () => Work.Operation(laid, extent, static (held, _, _) => Stated(held, [Role(held.Plane)]), stable: laid.Lead.Motion.IsNone, numbers: laid.Plane is MosaicPlane.Pieces)),
            Tiling.Typeset page => from aspect in page.Page.FontSpacing
                                       ? GlyphFonts.Open(page.Sheet.Fonts.Head, 1).Map(static font => {
                                           using NSFont face = font;
                                           return (float)(face.MaximumAdvancement.Width / (face.Ascender - face.Descender + face.Leading));
                                       })
                                       : page.Page.Aspect
                                   let sheet = (Picture)new Picture.Generated(page.Sheet.Extent, page.Sheet)
                                   select page.Whole.Match(
                                       Some: whole => Parted(page, sheet, aspect, Tables(whole.Work, sheet, aspect, whole.Extent), whole, extent),
                                       None: () => Work.Operation((Field: page, Sheet: sheet, Aspect: aspect), extent, static (held, _, _) => Stated(held.Field, held.Sheet, held.Aspect, [Role(held.Field.Plane)]),
                                           stable: page.Lead.Motion.IsNone)),
            Tiling.Glyphs glyphs => Fault.Unless(extent == glyphs.Extent, MetalReason.Mismatch, (extent, glyphs.Extent)).Map(_ => Work.Draw(glyphs, glyphs.Extent, GlyphFonts.Drawn)),
        };

    // --- [MOSAICS]

    private static imaging_mosaic_role Role(MosaicPlane plane)
        => plane switch {
            MosaicPlane.Shown => imaging_mosaic_role.shown,
            MosaicPlane.Surface => imaging_mosaic_role.surface,
            MosaicPlane.Pieces => imaging_mosaic_role.pieces,
            MosaicPlane.Edges => imaging_mosaic_role.edges,
        };

    private static imaging_mosaic Parameters(Tiling.Laid laid)
        => laid.Mosaic.Parameters(working: laid.Working, cuts_seed: laid.Cuts.Parameters(), setting_seed: laid.Faces.Parameters(),
            course_interval: laid.Lead.Moved.Seconds, course_motion: laid.Lead.Moved.Field, texels: (laid.Drawing.Map(static held => held.Extent) || laid.Points.Map(static held => held.Extent))
                .Map(static extent => new Point(extent.Width, extent.Height).Parameters()).IfNone(default(shading_kernel_origin)),
            numbers: laid.Drawing.Map(static held => held.Greatest).IfNone(0u), origin: default, whole: default);

    private static PlannedOperation Stated(Tiling.Laid laid, Seq<imaging_mosaic_role> written)
        => PlannedOperation.Of(nameof(Planners.imaging_mosaic_plan), _ => Parameters(laid), written, [
            (imaging_mosaic_role.picture, laid.Input), (imaging_mosaic_role.detail, laid.Detail), (imaging_mosaic_role.drawing, laid.Drawing.Map(static held => held.Regions)),
            (imaging_mosaic_role.distances, laid.Drawing.Bind(static held => held.Distances)),
            (imaging_mosaic_role.points, laid.Points.Map(static held => held.Places)), (imaging_mosaic_role.glasses, laid.Glasses), (imaging_mosaic_role.borders, laid.Borders),
            .. laid.Lead.Guides.Map(static guide => (imaging_mosaic_role.guides + (uint)guide.Kind, guide.Source)),
        ]).Following(laid.Lead.Motion.IsSome);

    [Description("What the pieces of a whole mosaic are drawn from, by the role each has: their colors, the pieces themselves where they are laid one by one, and the contours they are cut along")]
    private static Fin<Seq<(imaging_mosaic_role Role, Picture Table)>> Tables(Tiling.Laid laid, PixelExtent extent, Seq<int> omitted) {
        bool single = laid.Mosaic.Arrangement is MosaicArrangement.Rows or MosaicArrangement.Points;
        bool cut = laid.Mosaic.Arrangement is MosaicArrangement.Drawing || (single && (laid.Lead.Outlines.IsSome || laid.Mosaic.Course.Contrast > 0f));
        Seq<imaging_mosaic_role> roles = [imaging_mosaic_role.colors, .. single ? Seq(imaging_mosaic_role.tesserae) : [], .. cut ? Seq(imaging_mosaic_role.contours) : []];
        KernelRun run = Stated(laid, roles).Run(extent, laid.Lead.Motion.IsSome ? None : Some(Reliefs.Version(Parameters(laid))), roles.Map(static KernelOutput (_) => new KernelOutput.Picture()));
        return omitted.IsEmpty ? Named(run.Values())
            : from asked in Stated(laid, [imaging_mosaic_role.colors]).Asked(extent)
              from size in asked.Size.ToFin(Fault.Of(MetalReason.Missing, imaging_mosaic_role.colors))
              from marks in Picture.Table(Marked(size), size.Width)
              select Named(new Picture.Pattern(size, Texels(run.Values()) + Texels(marks)) { Stated = new PixelContent.Values() });

        Seq<(imaging_mosaic_role Role, Picture Table)> Named(Picture colors)
            => roles.Map((role, index) => (role, index is 0 ? colors : run.Values(index, whole: role is imaging_mosaic_role.tesserae))).Strict();

        Vector4[] Marked(PixelExtent size) {
            FrozenSet<int> left = omitted.ToFrozenSet();
            return [.. Enumerable.Range(1, size.Width * size.Height).Select(number => left.Contains(number) ? new Vector4(0f, 0f, 0f, -2f) : Vector4.Zero)];
        }

        static Field Texels(Picture table) => Field.Of(Some(table), Sampling.Nearest, area: UnitRect.Unit);
    }

    [Description("The pixels of a mosaic whose tables stand. The size of a table tells how many pieces stand across and down")]
    private static Work Parted(Tiling.Laid laid, Seq<(imaging_mosaic_role Role, Picture Table)> tables, LaidWhole<Tiling.Laid> whole, PixelExtent extent)
        => Work.Operation((Laid: laid with { Whole = None, Detail = None, Glasses = None, Borders = None, Points = None, Lead = new() }, Tables: tables, whole.Canvas, whole.Origin), extent, static (held, size, textures) => {
            (Picture table, int margin) = held.Tables.Find(static row => row.Role is imaging_mosaic_role.tesserae).Map(static row => (row.Table, 0))
                .IfNone(() => (held.Tables[0].Table, 2 * (int)InternalMetalTypes.imaging_mosaic_margin));
            return textures(table).Bind(static texture => texture.Dimensions).Map(counted => {
                Point cells = held.Laid.Drawing.Map(static drawn => new Point(drawn.Extent.Width, drawn.Extent.Height)).IfNone(() => new Point(counted.Width - margin, counted.Height - margin));
                imaging_mosaic stated = Parameters(held.Laid) with {
                    texels = cells.Parameters(),
                    origin = held.Origin.Parameters(),
                    whole = held.Canvas == size ? default : new Point(held.Canvas.Width, held.Canvas.Height).Parameters(),
                };
                return PlannedOperation.Of(nameof(Planners.imaging_mosaic_plan), stated, Role(held.Laid.Plane), [
                    (imaging_mosaic_role.picture, held.Laid.Input), (imaging_mosaic_role.drawing, held.Laid.Drawing.Map(static drawn => drawn.Regions)),
                    (imaging_mosaic_role.distances, held.Laid.Drawing.Bind(static drawn => drawn.Distances)), .. held.Tables.Map(static row => (row.Role, new PlannedSource(row.Table))),
                ]);
            });
        }, stable: laid.Lead.Motion.IsNone, numbers: laid.Plane is MosaicPlane.Pieces);

    // --- [PAGES]

    private static imaging_glyph_role Role(PagePlane plane)
        => plane switch {
            PagePlane.Shown => imaging_glyph_role.shown,
            PagePlane.Letters => imaging_glyph_role.choices,
            PagePlane.Inks => imaging_glyph_role.inks,
        };

    private static imaging_glyph_page Parameters(Tiling.Typeset page, float aspect)
        => page.Page.Parameters(working: page.Working, luminance: page.Working.Luminance, side: (uint)page.Sheet.Side, count: (uint)page.Sheet.Count,
            weights: page.Letters.IsSome ? (uint)page.Sheet.Weights : 1u, letters: page.Letters.Map(static held => (uint)held.Count).IfNone(0u), texels: default,
            seed: page.Seed.Parameters(), origin: default, whole: default, course_interval: page.Lead.Moved.Seconds, course_motion: page.Lead.Moved.Field) with { aspect = aspect };

    private static PlannedOperation Stated(Tiling.Typeset page, Picture sheet, float aspect, Seq<imaging_glyph_role> written)
        => PlannedOperation.Of(nameof(Planners.imaging_glyph_plan), _ => Parameters(page, aspect), written, [
            (imaging_glyph_role.picture, page.Input), (imaging_glyph_role.sheet, sheet), (imaging_glyph_role.detail, page.Detail), (imaging_glyph_role.text, page.Letters.Map(static held => held.Places)),
            .. page.Lead.Guides.Map(static guide => (imaging_glyph_role.guides + (uint)guide.Kind, guide.Source)),
        ]).Following(page.Lead.Motion.IsSome) with { Resizes = page.Plane is not PagePlane.Shown };

    [Description("What a whole page is printed from, by the role each table has: the character and the ink of each cell, and the cells with the contours they stop at where they stand on rows")]
    private static Seq<(imaging_glyph_role Role, Picture Table)> Tables(Tiling.Typeset page, Picture sheet, float aspect, PixelExtent extent) {
        Seq<imaging_glyph_role> roles = [imaging_glyph_role.choices, imaging_glyph_role.inks, .. page.RequiresCellLayout ? Seq(imaging_glyph_role.cells) : [],
            .. page.RequiresCellLayout && (page.Lead.Outlines.IsSome || page.Page.Course.Contrast > 0f) ? Seq(imaging_glyph_role.contours) : []];
        KernelRun run = Stated(page, sheet, aspect, roles).Run(extent, page.Lead.Motion.IsSome ? None : Some(Reliefs.Version(Parameters(page, aspect))), roles.Map(static KernelOutput (_) => new KernelOutput.Picture()));
        return roles.Map((role, index) => (role, run.Values(index, whole: role is imaging_glyph_role.cells))).Strict();
    }

    private static Work Parted(Tiling.Typeset page, Picture sheet, float aspect, Seq<(imaging_glyph_role Role, Picture Table)> tables, LaidWhole<Tiling.Typeset> whole, PixelExtent extent)
        => page.Plane is PagePlane.Shown
            ? Work.Operation((Page: page with { Whole = None, Detail = None, Letters = None, Lead = new() }, Sheet: sheet, Aspect: aspect, Tables: tables, whole.Canvas, whole.Origin), extent, static (held, _, textures) =>
                textures(held.Tables[int.Min(2, held.Tables.Count - 1)].Role is imaging_glyph_role.cells ? held.Tables[2].Table : held.Tables[0].Table).Bind(static texture => texture.Dimensions).Map(cells =>
                    PlannedOperation.Of(nameof(Planners.imaging_glyph_plan), Parameters(held.Page, held.Aspect) with {
                        texels = new Point(cells.Width, cells.Height).Parameters(),
                        origin = held.Origin.Parameters(),
                        whole = new Point(held.Canvas.Width, held.Canvas.Height).Parameters(),
                    }, imaging_glyph_role.shown, [
                        (imaging_glyph_role.picture, held.Page.Input), (imaging_glyph_role.sheet, held.Sheet), .. held.Tables.Map(static row => (row.Role, new PlannedSource(row.Table))),
                    ])), stable: page.Lead.Motion.IsNone)
            : Work.Operation((whole.Work with { Plane = page.Plane }, Sheet: sheet, Aspect: aspect), whole.Extent, static (held, _, _) => Stated(held.Item1, held.Sheet, held.Aspect, [Role(held.Item1.Plane)]), stable: page.Lead.Motion.IsNone);
}
