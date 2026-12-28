using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Globalization;
using System.Numerics;
using System.Numerics.Tensors;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using Wacton.Unicolour;

namespace Rasm.Imaging.Painting;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Tiling : ProceduralField {
    [Description("Pieces set over a picture, each in the color of what it covers or of a glass on hand")]
    public sealed record Laid(Picture Input, Mosaic Mosaic, HashSeed Cuts, HashSeed Faces, Gamut Working) : Tiling {
        [Description("What the rows follow, are cut along and move with")] public FormLead Lead { get; init; } = new();
        public Option<Picture> Detail { get; init; }
        public Option<Picture> Glasses { get; init; }
        public Option<Picture> Borders { get; init; }

        [Description("Number of the piece at each pixel, 0 between pieces, with the greatest of those numbers")]
        public Option<(Picture Regions, uint Greatest)> Drawing { get; init; }

        [Description("Middle of a piece in each texel, in pixels right and down and below 0 for none, with the size of that picture. The points arrangement sets a piece at each")]
        public Option<(Picture Places, PixelExtent Extent)> Points { get; init; }
    }

    [Description("A picture set in the characters of a sheet")]
    public sealed record Typeset(Picture Input, GlyphPage Page, Glyphs Sheet, HashSeed Seed, Gamut Working) : Tiling {
        [Description("What the rows of characters follow, stop at and move with")] public FormLead Lead { get; init; } = new();
    }

    public sealed record Glyphs : Tiling {
        public Seq<string> Elements { get; }
        public Option<string> Font { get; }
        public double Cell { get; }
        public int Columns { get; }
        public PixelExtent Extent { get; }

        private Glyphs(Seq<string> elements, Option<string> font, double cell, int columns, PixelExtent extent) => (Elements, Font, Cell, Columns, Extent) = (elements, font, cell, columns, extent);

        public int Side => Extent.Width / Columns;

        [MethodShape]
        public static Fin<Glyphs> Validated(string characters, double cell, Option<string> font = default)
            => from sized in Fault.Unless(cell is > 0d and <= int.MaxValue, ImagingReason.Range, (characters, cell))
               let starts = StringInfo.ParseCombiningCharacters(characters)
               let glyphs = toSeq(starts.Zip(starts.Skip(1).Append(characters.Length), (start, end) => characters[start..end])).Strict()
               from distinct in Fault.Unless(
                   !glyphs.IsEmpty && glyphs.Distinct().Count == glyphs.Count
                   && glyphs.ForAll(static glyph => char.GetUnicodeCategory(glyph, 0)
                       is not (UnicodeCategory.Control or UnicodeCategory.LineSeparator or UnicodeCategory.ParagraphSeparator)),
                   ImagingReason.Range, (characters, cell))
               let side = (int)double.Ceiling(cell)
               let columns = (int)double.Ceiling(double.Sqrt(glyphs.Count))
               let rows = 1 + (glyphs.Count - 1) / columns
               from atlas in PixelExtent.Validated(int.CreateSaturating((long)columns * side), int.CreateSaturating((long)rows * side))
               select new Glyphs(glyphs, font, cell, columns, atlas);
    }
}

public sealed record MosaicGlass(
    Unicolour Color,
    [property: Description("Share of its color the glass returns as a mirror does, 1 for gold leaf")][property: Range(0d, 1d)] float Mirror = 0f);

public sealed partial record Mosaic : IEffect<Mosaic> {
    [Description("Time that breaks and sets the pieces anew")]
    public EffectClock Clock { get; init; } = EffectClock.Default with { Pace = 0f, Hold = Hold.MinValue };

    [Description("Glasses on hand, of which every piece takes the nearest. Without any it keeps the color of the picture")]
    public Seq<MosaicGlass> Glasses { get; init; }

    [Description("Glasses of the rows beside a contour, from the contour outward")]
    public Seq<MosaicGlass> Borders { get; init; }

    [Description("Middle of each piece as a share of the picture, which the points arrangement sets")]
    public Seq<Vector2> Points { get; init; }

    [Description("What rows of tesserae run along, in place of what the picture shows by itself")]
    public Option<FormGuides> Form { get; init; }

    [Description("Rendered plane that shows where tesserae shrink")]
    public Option<PlaneRole> DetailPlane { get; init; }

    [Description("Plane of whole numbers whose regions the drawing arrangement sets as pieces, as the shapes of a drawing or the labels of a frame. 0 is the lead between them")]
    public Option<PlaneRole> DrawingPlane { get; init; }

    private Option<PlaneRole> Regions => DrawingPlane.Filter(_ => Arrangement is MosaicArrangement.Drawing);

    public EffectNeeds Needs => (Clock.Reseeding with { Guides = DetailPlane.ToSeq() + Regions.ToSeq() }) + Form.Map(static guides => guides.Needs).IfNone(EffectNeeds.None);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        return from detail in DetailPlane.Traverse(context.Required).As()
               from drawing in Regions.Traverse(role => context.Required(role).Bind(regions => Greatest(regions).Map(greatest => (Regions: regions, Greatest: greatest)))).As()
               from lead in Form.Traverse(guides => guides.Led(input, context.Encoding, (float)Course.Smoothing.Pixels(context.Canvas), context)).As()
               from glasses in Table(Glasses)
               from borders in Table(Borders)
               from points in Points.IsEmpty ? Fin.Succ(Option<(Picture Places, PixelExtent Extent)>.None) : Placed(context).Map(Some)
               let draw = Clock.At(context).Period
               select Some(context.Replacement(new Tiling.Laid(input, this, context.Seeded(Cuts.Seed, draw), context.Seeded(Setting.Seed, draw), context.Working) {
                   Lead = lead.IfNone(static () => new FormLead()), Detail = detail, Drawing = drawing, Glasses = glasses, Borders = borders, Points = points,
               }));

        Fin<Option<Picture>> Table(Seq<MosaicGlass> held)
            => held.IsEmpty
                ? Option<Picture>.None
                : Picture.Table([.. held.Map(glass => context.Working.Linear(glass.Color) with { W = glass.Mirror })]).Map(Some);
    }

    private Fin<(Picture Places, PixelExtent Extent)> Placed(EffectContext context) {
        const int Columns = 1 << 12;
        int rows = (Points.Count + Columns - 1) / Columns;
        int columns = rows is 1 ? Points.Count : Columns;
        return from places in Picture.Table([.. Points.Map(point => new Vector4(context.Extent.Point(point), 0f, 0f)), .. Enumerable.Repeat(new Vector4(-1f), rows * columns - Points.Count)], columns)
               from extent in PixelExtent.Validated(columns, rows)
               select (places, extent);
    }

    private static Fin<uint> Greatest(Picture regions)
        => regions switch {
            Picture.Generated { Field: VectorView { Reading: VectorReading.Shape, Drawing: var drawing } }
                => drawing.Shapes().Map(static (shape, index) => shape.Number.IfNone((uint)index + 1u)).Max(0u),
            Picture.Image { Source: PixelSource.Frame { Data: { Content: PixelContent.Values { Whole: true }, UInt32Samples: var samples } } }
                => samples.Map(static held => Enumerable.Range(0, held.Height).Max(row => TensorPrimitives.Max(held.Span.GetRowSpan(row))))
                    .ToFin(Fault.Of(ImagingReason.Missing, nameof(PixelFrame.UInt32Samples))),
            _ => Fault.Of(ImagingReason.Unsupported, regions.Content),
        };
}

public sealed partial record GlyphPage : IEffect<GlyphPage> {
    public static Seq<EffectLook<GlyphPage>> Looks => [
        .. Presets.Map(static preset => new EffectLook<GlyphPage>(preset.Key, preset.Value) { Caption = preset.Title }),
        new("Binary", Default with { Characters = " 01" }),
        new("Numbers", Default with { Characters = " 0123456789" }),
        new("Arithmetic", Default with { Characters = " +-*/=<>^%" }),
        new("Latin", Default with { Characters = " ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz" }),
        new("Mixed", Default with { Characters = " .:-=+*#%@01xX" }),
    ];

    [Description("Graphemes the page is set in, a character for each. A cell takes the one with the ink its light asks for")]
    public string Characters { get; init; } = " .:-=+*#%@";

    [Description("PostScript name of an installed font face. Leave unset for the host's monospaced font")]
    public Option<string> Font { get; init; }

    [Description("What rows of characters run along once they follow a form, in place of what the picture shows by itself")]
    public Option<FormGuides> Form { get; init; }

    [Description("Whether cells are as wide as the font spaces its characters, in place of the stated proportion")]
    public bool FontSpacing { get; init; }

    [Description("Time that draws new characters and colors for the cells")]
    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.Create(NodaTime.Duration.FromSeconds(0.25d)) };

    public EffectNeeds Needs => (Jitter is 0f && Coloring is not GlyphColoring.PerCell ? EffectNeeds.None : Clock.Reseeding) + Form.Map(static guides => guides.Needs).IfNone(EffectNeeds.None);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from sheet in Tiling.Glyphs.Validated(Characters, Size.Pixels(context.Canvas), Font)
           from lead in Form.Traverse(guides => guides.Led(input, context.Encoding, (float)Course.Smoothing.Pixels(context.Canvas), context)).As()
           select Some(context.Replacement(new Tiling.Typeset(input, this, sheet, context.Seeded(Seed, Clock.At(context).Period), context.Working) { Lead = lead.IfNone(static () => new FormLead()) }));
}
