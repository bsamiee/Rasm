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

        [Description("Number of the piece at each pixel, 0 between pieces, with the greatest of those numbers and the size it was drawn at. The pixels to the nearest edge of the drawing keep a slow slant smooth. Without them an edge is found between the numbers")]
        public Option<(Picture Regions, uint Greatest, PixelExtent Extent, Option<Picture> Distances)> Drawing { get; init; }

        [Description("Middle of a piece in each texel, in pixels right and down and below 0 for none, with the size of that picture. The points arrangement sets a piece at each")]
        public Option<(Picture Places, PixelExtent Extent)> Points { get; init; }
    }

    [Description("A picture set in the characters of a sheet")]
    public sealed record Typeset(Picture Input, GlyphPage Page, Glyphs Sheet, HashSeed Seed, Gamut Working) : Tiling {
        [Description("What the rows of characters follow, stop at and move with")] public FormLead Lead { get; init; } = new();
        [Description("Where cells shrink, weighed by the tone of the rows")] public Option<Picture> Detail { get; init; }

        [Description("Place on the sheet of each letter of a text in reading order, in red, with their count. Cells take them in turn. Without one a cell takes the character its light asks for")]
        public Option<(Picture Places, int Count)> Letters { get; init; }
    }

    [Description("Characters on one sheet, each in a square tile, all of them in one face before the next")]
    public sealed record Glyphs : Tiling {
        public Seq<string> Elements { get; }
        [Description("PostScript names of installed faces. The host's monospaced one without any")]
        public Seq<string> Fonts { get; }
        public double Cell { get; }
        public int Columns { get; }
        public PixelExtent Extent { get; }

        private Glyphs(Seq<string> elements, Seq<string> fonts, double cell, int columns, PixelExtent extent) => (Elements, Fonts, Cell, Columns, Extent) = (elements, fonts, cell, columns, extent);

        public int Side => Extent.Width / Columns;

        [Description("Times each character stands on the sheet, once in every face")]
        public int Weights => int.Max(1, Fonts.Count);

        public int Count => Elements.Count * Weights;

        [MethodShape]
        public static Fin<Glyphs> Validated(string characters, double cell, Seq<string> fonts = default) => Laid(Split(characters), cell, fonts);

        [Description("The characters of a text, each once, and the place among them of every letter in reading order. A line that ends reads as a space")]
        public static Fin<(Glyphs Sheet, Seq<int> Letters)> Reading(string text, double cell, Seq<string> fonts = default) {
            Seq<string> letters = Split(text).Map(static letter => Breaks(letter) ? " " : letter).Strict();
            Seq<string> characters = letters.Distinct().Strict();
            FrozenDictionary<string, int> places = characters.Index().ToFrozenDictionary(static held => held.Item, static held => held.Index, StringComparer.Ordinal);
            return Laid(characters, cell, fonts).Map(sheet => (sheet, letters.Map(letter => places[letter]).Strict()));
        }

        private static Fin<Glyphs> Laid(Seq<string> characters, double cell, Seq<string> fonts)
            => from sized in Fault.Unless(cell is > 0d and <= int.MaxValue, ImagingReason.Range, (characters, cell))
               from distinct in Fault.Unless(
                   !characters.IsEmpty && characters.Distinct().Count == characters.Count && !characters.Exists(Breaks), ImagingReason.Range, (characters, cell))
               let count = characters.Count * int.Max(1, fonts.Count)
               let side = (int)double.Ceiling(cell)
               let columns = (int)double.Ceiling(double.Sqrt(count))
               let rows = 1 + (count - 1) / columns
               from atlas in PixelExtent.Validated(int.CreateSaturating((long)columns * side), int.CreateSaturating((long)rows * side))
               select new Glyphs(characters, fonts, cell, columns, atlas);

        private static Seq<string> Split(string text) {
            int[] starts = StringInfo.ParseCombiningCharacters(text);
            return toSeq(starts.Zip(starts.Skip(1).Append(text.Length), (start, end) => text[start..end])).Strict();
        }

        private static bool Breaks(string character)
            => char.GetUnicodeCategory(character, 0) is UnicodeCategory.Control or UnicodeCategory.LineSeparator or UnicodeCategory.ParagraphSeparator;
    }

    // --- [TABLES]

    [Description("Rows of numbers in a picture a plan looks them up in, with the size it has. A fill stands past the last")]
    internal static Fin<(Picture Entries, PixelExtent Extent)> Table(Seq<Vector4> entries, Vector4 fill) {
        const int Columns = 1 << 12;
        int rows = (entries.Count + Columns - 1) / Columns;
        int columns = rows is 1 ? entries.Count : Columns;
        return from table in Picture.Table([.. entries, .. Enumerable.Repeat(fill, rows * columns - entries.Count)], columns)
               from extent in PixelExtent.Validated(columns, rows)
               select (table, extent);
    }
}

public sealed record MosaicGlass(
    Unicolour Color,
    [property: Description("Share of its color the glass returns as a mirror does, 1 for gold leaf")][property: Range(0d, 1d)] float Mirror = 0f) {
    [Description("Leaves out every piece that takes this color, so the bed shows in its place")]
    public bool Omitted { get; init; }
}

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
               from drawing in Regions.Traverse(role => context.Required(role).Bind(Numbered)).As()
               from lead in Form.Traverse(guides => guides.Led(input, context.Encoding, (float)Course.Smoothing.Pixels(context.Canvas), context)).As()
               from glasses in Table(Glasses)
               from borders in Table(Borders)
               from points in Points.IsEmpty ? Fin.Succ(Option<(Picture Places, PixelExtent Extent)>.None)
                   : Tiling.Table(Points.Map(point => new Vector4(context.Extent.Point(point), 0f, 0f)), new Vector4(-1f)).Map(Some)
               let draw = Clock.At(context).Period
               select Some(context.Replacement(new Tiling.Laid(input, this, context.Seeded(Cuts.Seed, draw), context.Seeded(Setting.Seed, draw), context.Working) {
                   Lead = lead.IfNone(static () => new FormLead()), Detail = detail, Drawing = drawing, Glasses = glasses, Borders = borders, Points = points,
               }));

        Fin<Option<Picture>> Table(Seq<MosaicGlass> held)
            => held.IsEmpty
                ? Option<Picture>.None
                : Picture.Table([.. held.Map(glass => context.Working.Linear(glass.Color) with { W = glass.Omitted ? -1f : glass.Mirror })]).Map(Some);
    }

    [Description("Regions of a drawing with the greatest of their numbers and the size they were drawn at, which can be another than that of the picture")]
    private static Fin<(Picture Regions, uint Greatest, PixelExtent Extent, Option<Picture> Distances)> Numbered(Picture regions)
        => regions switch {
            Picture.Generated { Extent: var extent, Field: VectorView { Reading: VectorReading.Shape } view }
                => (regions, view.Drawing.Shapes().Map(static (shape, index) => shape.Number.IfNone((uint)index + 1u)).Max(0u), extent, Some((view with { Reach = 1f }).Picture(VectorReading.Distance))),
            Picture.Image { Source: PixelSource.Frame { Data: { Content: PixelContent.Values { Whole: true }, Extent: var extent, UInt32Samples: var samples } } }
                => samples.Map(held => (regions, Enumerable.Range(0, held.Height).Max(row => TensorPrimitives.Max(held.Span.GetRowSpan(row))), extent, Option<Picture>.None))
                    .ToFin(Fault.Of(ImagingReason.Missing, nameof(PixelFrame.UInt32Samples))),
            _ => Fault.Of(ImagingReason.Unsupported, regions.Content),
        };
}

public sealed partial record GlyphPage : IEffect<GlyphPage> {
    public static Seq<EffectLook<GlyphPage>> Looks => [
        .. Presets.Map<EffectLook<GlyphPage>>(static preset => preset),
        new("Binary", Default with { Characters = " 01" }),
        new("Numbers", Default with { Characters = " 0123456789" }),
        new("Arithmetic", Default with { Characters = " +-*/=<>^%" }),
        new("Latin", Default with { Characters = " ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz" }),
        new("Mixed", Default with { Characters = " .:-=+*#%@01xX" }),
    ];

    [Description("Graphemes the page is set in, a character for each. A cell takes the one with the ink its light asks for")]
    public string Characters { get; init; } = " .:-=+*#%@";

    [Description("Text to set in place of those characters, a letter for each cell in reading order. It begins again where it ends, and stays on what moves once the page follows a shot")]
    public Option<string> Words { get; init; }

    [Description("PostScript name of an installed font face. Leave unset for the host's monospaced font")]
    public Option<string> Font { get; init; }

    [Description("PostScript names of further faces, as the lighter and bolder weights of that font. A letter of a text takes the one with the ink its light asks for")]
    public Seq<string> Weights { get; init; }

    [Description("Rendered plane that shows where cells shrink, by the detail the rows state")]
    public Option<PlaneRole> DetailPlane { get; init; }

    [Description("What rows of characters run along once they follow a form, in place of what the picture shows by itself")]
    public Option<FormGuides> Form { get; init; }

    [Description("Whether cells are as wide as the font spaces its characters, in place of the stated proportion")]
    public bool FontSpacing { get; init; }

    [Description("Time that draws new characters and colors for the cells")]
    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.Create(NodaTime.Duration.FromSeconds(0.25d)) };

    public EffectNeeds Needs => (Jitter is 0f && Coloring is not GlyphColoring.PerCell ? EffectNeeds.None : Clock.Reseeding) + new EffectNeeds { Guides = DetailPlane.ToSeq() } + Form.Map(static guides => guides.Needs).IfNone(EffectNeeds.None);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from detail in DetailPlane.Traverse(context.Required).As()
           let cell = Size.Pixels(context.Canvas)
           let faces = (Font.ToSeq() + Weights).Strict()
           from set in Words.Match(
               Some: text => Tiling.Glyphs.Reading(text, cell, faces),
               None: () => Tiling.Glyphs.Validated(Characters, cell, faces).Map(static sheet => (Sheet: sheet, Letters: Seq<int>())))
           from letters in set.Letters.IsEmpty ? Fin.Succ(Option<(Picture Places, int Count)>.None)
               : Tiling.Table(set.Letters.Map(static place => new Vector4(place, 0f, 0f, 0f)), Vector4.Zero).Map(table => Some((table.Entries, set.Letters.Count)))
           from lead in Form.Traverse(guides => guides.Led(input, context.Encoding, (float)Course.Smoothing.Pixels(context.Canvas), context)).As()
           select Some(context.Replacement(new Tiling.Typeset(input, this, set.Sheet, context.Seeded(Seed, Clock.At(context).Period), context.Working) {
               Lead = lead.IfNone(static () => new FormLead()), Detail = detail, Letters = letters,
           }));
}
