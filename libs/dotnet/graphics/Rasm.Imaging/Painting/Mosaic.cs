using System.ComponentModel.DataAnnotations;
using System.Drawing;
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

public enum MosaicPlane {
    Shown,
    Surface,
    Pieces,
    Edges,
}

public enum PagePlane {
    Shown,
    Letters,
    Inks,
}

public sealed record LaidWhole<T>(T Work, PixelExtent Extent, PixelExtent Canvas, Point Origin) where T : Tiling;

public closed record Tiling : PictureGenerator {
    public sealed record Laid(Picture Input, Mosaic Mosaic, HashSeed Cuts, HashSeed Faces, Gamut Working) : Tiling {
        public FormLead Lead { get; init; } = new();
        public Option<Picture> Detail { get; init; }
        public Option<Picture> Glasses { get; init; }
        public Option<Picture> Borders { get; init; }

        public Option<(Picture Regions, uint Greatest, PixelExtent Extent, Option<Picture> Distances)> Drawing { get; init; }

        public Option<(Picture Places, PixelExtent Extent)> Points { get; init; }

        public Seq<int> Omitted { get; init; }
        public MosaicPlane Plane { get; init; }
        public Option<LaidWhole<Laid>> Whole { get; init; }
    }

    public sealed record Typeset(Picture Input, GlyphPage Page, Glyphs Sheet, HashSeed Seed, Gamut Working) : Tiling {
        public FormLead Lead { get; init; } = new();
        public Option<Picture> Detail { get; init; }

        public Option<(Picture Places, int Count)> Letters { get; init; }
        public PagePlane Plane { get; init; }
        public Option<LaidWhole<Typeset>> Whole { get; init; }

        public bool RequiresCellLayout => Page.Course.Following > 0f || Page.Rows.Finest > 1f || Page.Course.Contrast > 0f || Lead.Outlines.IsSome || Lead.Motion.IsSome;
    }

    public sealed record Glyphs : Tiling {
        public Seq<string> Elements { get; }
        public Seq<string> Fonts { get; }
        public double Cell { get; }
        public int Columns { get; }
        public PixelExtent Extent { get; }

        private Glyphs(Seq<string> elements, Seq<string> fonts, double cell, int columns, PixelExtent extent) => (Elements, Fonts, Cell, Columns, Extent) = (elements, fonts, cell, columns, extent);

        public int Side => Extent.Width / Columns;

        public int Weights => int.Max(1, Fonts.Count);

        public int Count => Elements.Count * Weights;

        public Seq<string> Text(PixelFrame letters)
            => toSeq(Range(0, letters.Size.Height)).Map(row => string.Concat(letters.View.Span.GetRowSpan(row).ToArray().Select(cell => cell.W is 0f ? " " : Elements[(int)cell.X % Elements.Count]))).Strict();

        [MethodShape]
        public static Fin<Glyphs> Validated(string characters, double cell, Seq<string> fonts = default) => Arranged(Split(characters), cell, fonts);

        public static Fin<(Glyphs Sheet, Seq<int> Letters)> Reading(string text, double cell, Seq<string> fonts = default) {
            Seq<string> letters = Split(text).Map(static letter => Breaks(letter) ? " " : letter).Strict();
            Seq<string> characters = letters.Distinct().Strict();
            FrozenDictionary<string, int> places = characters.Index().ToFrozenDictionary(static held => held.Item, static held => held.Index, StringComparer.Ordinal);
            return Arranged(characters, cell, fonts).Map(sheet => (sheet, letters.Map(letter => places[letter]).Strict()));
        }

        private static Fin<Glyphs> Arranged(Seq<string> characters, double cell, Seq<string> fonts)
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
    [property: Range(0d, 1d)] float Mirror = 0f) {
    public bool Omitted { get; init; }
}

public sealed partial record Mosaic : IEffect<Mosaic> {
    public EffectClock Clock { get; init; } = EffectClock.Default with { Pace = 0f, Hold = Hold.MinValue };

    public Seq<MosaicGlass> Glasses { get; init; }

    public Seq<MosaicGlass> Borders { get; init; }

    public Seq<Vector2> Points { get; init; }

    public Option<FormGuides> Form { get; init; }

    public Option<PlaneRole> DetailPlane { get; init; }

    public Option<PlaneRole> DrawingPlane { get; init; }

    public Seq<int> Omitted { get; init; }

    private Option<PlaneRole> Regions => DrawingPlane.Filter(_ => Arrangement is MosaicArrangement.Drawing);

    public EffectNeeds Needs => (Clock.Reseeding with { Guides = DetailPlane.ToSeq() + Regions.ToSeq() }) + Form.Map(static guides => guides.Needs).IfNone(EffectNeeds.None);

    public Option<EffectReach> Reach(EffectContext context) => new EffectReach(0);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => Drawn(input, context).Map(laid => Some(context.Replacement(laid)));

    public Fin<Picture> Read(Picture input, EffectContext context, MosaicPlane plane) => Drawn(input, context).Map(laid => context.Generated(laid with { Plane = plane }));

    private Fin<Tiling.Laid> Drawn(Picture input, EffectContext context)
        => context.Window.Match(
            Some: held => from whole in context.Entire(input)
                          from laid in Laid(whole.Input, whole.Context)
                          select laid with { Input = input, Whole = Some(new LaidWhole<Tiling.Laid>(laid, whole.Context.Extent, held.Extent, held.Origin)) },
            None: () => Laid(input, context));

    private Fin<Tiling.Laid> Laid(Picture input, EffectContext context) {
        return from detail in DetailPlane.Traverse(context.Required).As()
               from drawing in Regions.Traverse(role => context.Required(role).Bind(Numbered)).As()
               from lead in Form.Traverse(guides => guides.Led(input, context.Encoding, (float)Course.Smoothing.Pixels(context.Canvas), context)).As()
               from glasses in Table(Glasses)
               from borders in Table(Borders)
               from points in Points.IsEmpty ? Fin.Succ(Option<(Picture Places, PixelExtent Extent)>.None)
                   : Tiling.Table(Points.Map(point => new Vector4(context.Extent.Point(point), 0f, 0f)), new Vector4(-1f)).Map(Some)
               let draw = Clock.At(context).Period
               select new Tiling.Laid(input, this, context.Seeded(Cuts.Seed, draw), context.Seeded(Setting.Seed, draw), context.Working) {
                   Lead = lead.IfNone(static () => new FormLead()), Detail = detail, Drawing = drawing, Glasses = glasses, Borders = borders, Points = points, Omitted = Omitted,
               };

        Fin<Option<Picture>> Table(Seq<MosaicGlass> held)
            => held.IsEmpty
                ? Option<Picture>.None
                : Picture.Table([.. held.Map(glass => context.Working.Linear(glass.Color) with { W = glass.Omitted ? -1f : glass.Mirror })]).Map(Some);
    }

    private static Fin<(Picture Regions, uint Greatest, PixelExtent Extent, Option<Picture> Distances)> Numbered(Picture regions)
        => regions switch {
            Picture.Generated { Extent: var extent, Generator: VectorView { Reading: VectorReading.Shape } view }
                => (regions, view.Drawing.Shapes().Map(static (shape, index) => shape.Number.IfNone((uint)index + 1u)).Max(0u), extent, Some((view with { Reach = 1f }).Picture(VectorReading.Distance))),
            Picture.Image { Source: PixelSource.Frame { Data: { Content: PixelContent.Values { Whole: true }, Extent: var extent, UInt32Samples: var samples } } }
                => samples.Map(held => (regions, Enumerable.Range(0, held.Height).Max(row => TensorPrimitives.Max(held.Span.GetRowSpan(row))), extent, Option<Picture>.None))
                    .ToFin(Fault.Of(ImagingReason.Missing, nameof(PixelFrame.UInt32Samples))),
            Picture.Frame or Picture.InputPass or Picture.Guide or Picture.Image or Picture.Generated or Picture.Pattern or Picture.Composited or Picture.Kernel
                => Fault.Of(ImagingReason.Unsupported, regions.Content),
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

    public string Characters { get; init; } = " .:-=+*#%@";

    public Option<string> Words { get; init; }

    public Option<string> Font { get; init; }

    public Seq<string> Weights { get; init; }

    public Option<PlaneRole> DetailPlane { get; init; }

    public Option<FormGuides> Form { get; init; }

    public bool FontSpacing { get; init; }

    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.Create(NodaTime.Duration.FromSeconds(0.25d)) };

    public EffectNeeds Needs => (Jitter is 0f && Coloring is not GlyphColoring.PerCell ? EffectNeeds.None : Clock.Reseeding) + new EffectNeeds { Guides = DetailPlane.ToSeq() } + Form.Map(static guides => guides.Needs).IfNone(EffectNeeds.None);

    public Option<EffectReach> Reach(EffectContext context) => new EffectReach(0);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => Drawn(input, context).Map(page => Some(context.Replacement(page)));

    public Fin<(Picture Plane, Tiling.Glyphs Sheet)> Read(Picture input, EffectContext context, PagePlane plane)
        => Drawn(input, context).Map(page => (context.Generated(page with { Plane = plane }), page.Sheet));

    private Fin<Tiling.Typeset> Drawn(Picture input, EffectContext context)
        => context.Window.Match(
            Some: held => from whole in context.Entire(input)
                          from page in Set(whole.Input, whole.Context, context.Canvas)
                          select page with { Input = input, Whole = Some(new LaidWhole<Tiling.Typeset>(page, whole.Context.Extent, held.Extent, held.Origin)) },
            None: () => Set(input, context, context.Canvas));

    private Fin<Tiling.Typeset> Set(Picture input, EffectContext context, PixelExtent canvas)
        => from detail in DetailPlane.Traverse(context.Required).As()
           let cell = Size.Pixels(canvas)
           let faces = (Font.ToSeq() + Weights).Strict()
           from set in Words.Match(
               Some: text => Tiling.Glyphs.Reading(text, cell, faces),
               None: () => Tiling.Glyphs.Validated(Characters, cell, faces).Map(static sheet => (Sheet: sheet, Letters: Seq<int>())))
           from letters in set.Letters.IsEmpty ? Fin.Succ(Option<(Picture Places, int Count)>.None)
               : Tiling.Table(set.Letters.Map(static place => new Vector4(place, 0f, 0f, 0f)), Vector4.Zero).Map(table => Some((table.Entries, set.Letters.Count)))
           from lead in Form.Traverse(guides => guides.Led(input, context.Encoding, (float)Course.Smoothing.Pixels(context.Canvas), context)).As()
           select new Tiling.Typeset(input, this, set.Sheet, context.Seeded(Seed, Clock.At(context).Period), context.Working) {
               Lead = lead.IfNone(static () => new FormLead()), Detail = detail, Letters = letters,
           };
}
