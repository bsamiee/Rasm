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
using Rasm.Imaging.Painting;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;
using Rasm.Traversals;
using Riok.Mapperly.Abstractions;
using SuperLinq;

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

    internal static IO<Unit> Drawn(CommandScope scope, Tiling.Glyphs field, MPSImage destination)
        => (from colors in use(IO.lift(static () => Optional(CGColorSpace.CreateWithName(CGColorSpaceNames.ExtendedLinearSrgb))
                .ToFin(Fault.Of(ImagingReason.Unsupported, nameof(CGColorSpaceNames.ExtendedLinearSrgb)))))
            from fonts in field.Fonts.Map(Some).DefaultIfEmpty().MapM(font => use(IO.lift(() => Open(font, field.Side))))
            from sheet in IO.lift(() => new PixelFrame(default, field.Extent, field.Extent, new PixelContent.Values(), block => Fill(field, fonts, colors, block)))
            select Picture.Of(sheet)).Bracket().Bind(sheet => scope.Drawn(sheet, destination));

    private static void Fill(Tiling.Glyphs field, Seq<NSFont> fonts, CGColorSpace colors, Span<float> block) {
        using NSAutoreleasePool pool = new();
        int side = field.Side;
        int rows = field.Extent.Height / side;
        Seq<(Point Cell, string Text, NSStringAttributes Style, CGSize Size)> ink = fonts.Map(static font => new NSStringAttributes { Font = font, ForegroundColor = NSColor.White })
            .Bind(style => field.Elements.Map(text => (Text: text, Style: style))).Map((held, index) => (Cell: new Point(index % field.Columns, rows - 1 - index / field.Columns), held.Text, held.Style))
            .Filter(static held => !string.IsNullOrWhiteSpace(held.Text)).Map(static held => (held.Cell, held.Text, held.Style, held.Text.StringSize(held.Style))).Strict();
        double scale = side / ink.Fold(1d, static (most, glyph) => double.Max(most, double.Max(glyph.Size.Width, glyph.Size.Height)));
        block.Clear();
        fixed (float* texels = block) {
            using CGBitmapContext context = new(
                (nint)texels, field.Extent.Width, field.Extent.Height, 8 * sizeof(float), (nint)field.Extent.Width * 4 * sizeof(float), colors,
                CGBitmapFlags.PremultipliedLast | CGBitmapFlags.FloatComponents | CGBitmapFlags.ByteOrder32Little);
            using NSGraphicsContext? graphics = NSGraphicsContext.FromCGContext(context, initialFlippedState: false);
            NSGraphicsContext.GlobalSaveGraphicsState();
            try {
                NSGraphicsContext.CurrentContext = graphics;
                ignore(ink.Iter(held => {
                    context.SaveState();
                    double x = (double)held.Cell.X * side;
                    double y = (double)held.Cell.Y * side;
                    context.ClipToRect(new CGRect(x, y, side, side));
                    context.TranslateCTM((NFloat)(x + Margin(held.Size.Width)), (NFloat)(y + Margin(held.Size.Height)));
                    context.ScaleCTM((NFloat)scale, (NFloat)scale);
                    held.Text.DrawAtPoint(CGPoint.Empty, held.Style);
                    context.RestoreState();
                }));
            } finally {
                NSGraphicsContext.GlobalRestoreGraphicsState();
            }
        }

        double Margin(double length) => double.Round((side - scale * length) / 2d, MidpointRounding.ToEven);
    }
}

[Mapper(EnumMappingStrategy = EnumMappingStrategy.ByName, EnumMappingIgnoreCase = true, RequiredEnumMappingStrategy = RequiredMappingStrategy.Source, AutoUserMappings = false)]
internal static partial class Tilings {
    internal static Fin<Work> Encode(Tiling field, PixelExtent extent)
        => field switch {
            Tiling.Laid laid => (laid.Whole || Some(new LaidWhole<Tiling.Laid>(laid, extent, extent, Point.Empty)).Filter(_ => !laid.Omitted.IsEmpty)).Match(
                Some: whole => Tables(whole.Work, whole.Extent, laid.Omitted).Map(tables => Parted(laid, tables, whole, extent)),
                None: () => Work.Operation(laid, extent, static (held, _, _) => Stated(held, [Role(held.Plane)]), stable: laid.Lead.Motion.IsNone, numbers: laid.Plane is MosaicPlane.Pieces)),
            Tiling.Typeset page => (page.Page.FontSpacing ? GlyphFonts.Open(page.Sheet.Fonts.Head, 1).Map(static font => {
                using NSFont face = font;
                return (float)(face.MaximumAdvancement.Width / (face.Ascender - face.Descender + face.Leading));
            }) : page.Page.Aspect).Map(aspect => Typeset(page, extent, aspect)),
            Tiling.Glyphs glyphs => Fault.Unless(extent == glyphs.Extent, MetalReason.Mismatch, (extent, glyphs.Extent)).Map(_ => Work.Draw(glyphs, glyphs.Extent, GlyphFonts.Drawn)),
        };

    // --- [MOSAICS]

    private static partial imaging_mosaic_role Role(MosaicPlane plane);

    private static imaging_mosaic Parameters(Tiling.Laid laid)
        => laid.Mosaic.Parameters(cuts_seed: laid.Cuts.Parameters(), course_interval: laid.Lead.Moved.Seconds, course_motion: laid.Lead.Moved.Field,
            texels: (laid.Drawing.Map(static held => held.Extent) || laid.Points.Map(static held => held.Extent))
                .Map(static extent => new Point(extent.Width, extent.Height).Parameters()).IfNone(default(shading_kernel_origin)), numbers: laid.Drawing.Map(static held => held.Greatest).IfNone(0u), origin: default,
            whole: default, working: laid.Working, setting_seed: laid.Faces.Parameters());

    private static PlannedOperation Stated(Tiling.Laid laid, Seq<imaging_mosaic_role> written)
        => PlannedOperation.Of(nameof(Planners.imaging_mosaic_plan), _ => Parameters(laid), written, [
            (imaging_mosaic_role.picture, laid.Input), (imaging_mosaic_role.detail, laid.Detail), (imaging_mosaic_role.drawing, laid.Drawing.Map(static held => held.Regions)),
            (imaging_mosaic_role.distances, laid.Drawing.Bind(static held => held.Distances)),
            (imaging_mosaic_role.points, laid.Points.Map(static held => held.Places)), (imaging_mosaic_role.glasses, laid.Glasses), (imaging_mosaic_role.borders, laid.Borders),
            .. laid.Lead.Guides.Map(static guide => (imaging_mosaic_role.guides + (uint)guide.Kind, guide.Source)),
        ]).Following(laid.Lead.Motion.IsSome);

    private static Fin<Seq<(imaging_mosaic_role Role, Picture Table)>> Tables(Tiling.Laid laid, PixelExtent extent, Seq<int> omitted) {
        bool single = laid.Mosaic.Arrangement is MosaicArrangement.Rows or MosaicArrangement.Points;
        bool cut = laid.Mosaic.Arrangement is MosaicArrangement.Drawing || (single && (laid.Lead.Outlines.IsSome || laid.Mosaic.Course.Contrast > 0f));
        Seq<imaging_mosaic_role> roles = [imaging_mosaic_role.colors, .. single ? Seq(imaging_mosaic_role.tesserae) : [], .. cut ? Seq(imaging_mosaic_role.contours) : []];
        KernelRun run = Stated(laid, roles).Run(extent, laid.Lead.Motion.IsSome ? None : Some(Reliefs.Version(Parameters(laid))), roles.Map(static KernelOutput (_) => new KernelOutput.Picture()));
        return omitted.IsEmpty ? Named(run.Values())
            : from asked in Stated(laid, [imaging_mosaic_role.colors]).Asked(extent)
              from size in asked.Size.ToFin(Fault.Of(MetalReason.Missing, imaging_mosaic_role.colors))
              let count = size.Width * size.Height
              let rows = omitted.Filter(number => number > 0 && number <= count).ToArrayByIndex(count, static number => number - 1, static _ => new Vector4(0f, 0f, 0f, -2f))
              from marks in PixelFrame.From(ImmutableCollectionsMarshal.AsImmutableArray(rows), new PixelContent.Values(), size.Width)
              select Named(new Picture.Pattern(size, Texels(run.Values()) + Texels(Picture.Of(marks))) { Stated = marks.Content });

        Seq<(imaging_mosaic_role Role, Picture Table)> Named(Picture colors)
            => roles.Map((role, index) => (role, index is 0 ? colors : run.Values(index, whole: role is imaging_mosaic_role.tesserae))).Strict();

        static Field Texels(Picture table) => Field.Of(Some(table), Sampling.Nearest, area: UnitRect.Unit);
    }

    private static Work Parted(Tiling.Laid laid, Seq<(imaging_mosaic_role Role, Picture Table)> tables, LaidWhole<Tiling.Laid> whole, PixelExtent extent)
        => Work.Operation((Laid: laid with { Whole = None, Detail = None, Glasses = None, Borders = None, Points = None, Lead = new() }, Tables: tables, whole.Canvas, whole.Origin), extent, static (held, size, textures) => {
            (Picture table, int margin) = held.Tables.Find(static row => row.Role is imaging_mosaic_role.tesserae).Map(static row => (row.Table, 0))
                .IfNone(() => (held.Tables[0].Table, 2 * InternalMetalTypes.imaging_mosaic_margin));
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

    [MapEnumValue(PagePlane.Letters, imaging_glyph_role.choices)]
    private static partial imaging_glyph_role Role(PagePlane plane);

    private static imaging_glyph_page Parameters(Tiling.Typeset page, float aspect)
        => page.Page.Parameters(working: page.Working, luminance: page.Working.Luminance, side: (uint)page.Sheet.Side, count: (uint)page.Sheet.Count,
            weights: page.Letters.IsSome ? (uint)page.Sheet.Weights : 1u, letters: page.Letters.Map(static held => (uint)held.Count).IfNone(0u), seed: page.Seed.Parameters(),
            texels: default, origin: default, whole: default, course_interval: page.Lead.Moved.Seconds, course_motion: page.Lead.Moved.Field) with { aspect = aspect };

    private static PlannedOperation Stated(Tiling.Typeset page, Picture sheet, float aspect, Seq<imaging_glyph_role> written)
        => PlannedOperation.Of(nameof(Planners.imaging_glyph_plan), _ => Parameters(page, aspect), written, [
            (imaging_glyph_role.picture, page.Input), (imaging_glyph_role.sheet, sheet), (imaging_glyph_role.detail, page.Detail), (imaging_glyph_role.text, page.Letters.Map(static held => held.Places)),
            .. page.Lead.Guides.Map(static guide => (imaging_glyph_role.guides + (uint)guide.Kind, guide.Source)),
        ]).Following(page.Lead.Motion.IsSome) with { Resizes = page.Plane is not PagePlane.Shown };

    private static Seq<(imaging_glyph_role Role, Picture Table)> Tables(Tiling.Typeset page, Picture sheet, float aspect, PixelExtent extent) {
        Seq<imaging_glyph_role> roles = [imaging_glyph_role.choices, imaging_glyph_role.inks, .. page.RequiresCellLayout ? Seq(imaging_glyph_role.cells) : [],
            .. page.RequiresCellLayout && (page.Lead.Outlines.IsSome || page.Page.Course.Contrast > 0f) ? Seq(imaging_glyph_role.contours) : []];
        KernelRun run = Stated(page, sheet, aspect, roles).Run(extent, page.Lead.Motion.IsSome ? None : Some(Reliefs.Version(Parameters(page, aspect))), roles.Map(static KernelOutput (_) => new KernelOutput.Picture()));
        return roles.Map((role, index) => (role, run.Values(index, whole: role is imaging_glyph_role.cells))).Strict();
    }

    private static Work Typeset(Tiling.Typeset page, PixelExtent extent, float aspect) {
        Picture sheet = new Picture.Generated(page.Sheet.Extent, page.Sheet);
        return page.Whole.Match(
            Some: whole => page.Plane is PagePlane.Shown
                ? Work.Operation((Page: page with { Whole = None, Detail = None, Letters = None, Lead = new() }, Sheet: sheet, Aspect: aspect,
                    Tables: Tables(whole.Work, sheet, aspect, whole.Extent), whole.Canvas, whole.Origin), extent, static (held, _, textures) =>
                    textures(held.Tables.Find(static row => row.Role is imaging_glyph_role.cells).Map(static row => row.Table).IfNone(held.Tables[0].Table)).Bind(static texture => texture.Dimensions).Map(cells =>
                        PlannedOperation.Of(nameof(Planners.imaging_glyph_plan), Parameters(held.Page, held.Aspect) with {
                            texels = new Point(cells.Width, cells.Height).Parameters(),
                            origin = held.Origin.Parameters(),
                            whole = new Point(held.Canvas.Width, held.Canvas.Height).Parameters(),
                        }, imaging_glyph_role.shown, [
                            (imaging_glyph_role.picture, held.Page.Input), (imaging_glyph_role.sheet, held.Sheet), .. held.Tables.Map(static row => (row.Role, new PlannedSource(row.Table))),
                        ])), stable: page.Lead.Motion.IsNone)
                : Written(whole.Work with { Plane = page.Plane }, whole.Extent),
            None: () => Written(page, extent));

        Work Written(Tiling.Typeset field, PixelExtent size)
            => Work.Operation((Field: field, Sheet: sheet, Aspect: aspect), size, static (held, _, _) => Stated(held.Field, held.Sheet, held.Aspect, [Role(held.Field.Plane)]), stable: page.Lead.Motion.IsNone);
    }
}
