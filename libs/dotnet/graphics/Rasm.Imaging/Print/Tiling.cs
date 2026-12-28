using System.Globalization;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Wacton.Unicolour;

namespace Rasm.Imaging.Print;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Tiling : ProceduralField {
    public sealed record CellMeans(PixelPass Input) : Tiling {
        public static Fin<PixelPass.Generated> Fit(PixelPass input, PixelExtent extent, double width, double height) {
            return from pitch in Fault.Unless(width >= 0d && height >= 0d, ImagingReason.Range, (width, height))
                   from size in PixelExtent.Validated(Count(extent.Width, width), Count(extent.Height, height))
                   select new PixelPass.Generated(size, new CellMeans(input));

            static int Count(int pixels, double pitch) => pitch is 0d ? pixels : int.Clamp(int.CreateSaturating(double.Round(pixels / pitch, MidpointRounding.ToEven)), 1, pixels);
        }
    }

    // --- [MOSAICS]

    public sealed record MosaicCells(PixelPass Input, double Cell, float Grout, float Bevel, Vector2 Light, Unicolour GroutColor, ColorEncoding Encoding) : Tiling;

    public sealed record MosaicSites(
        PixelPass Input, float Pitch, NoiseBasis Sites, HashSeed Seed, float Grout, float Bevel, Vector2 Light, Unicolour GroutColor, ColorEncoding Encoding) : Tiling;

    // --- [GLYPHS]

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

    public sealed record GlyphTiles(
        PixelPass Input, Glyphs Atlas, GlyphColoring Coloring, float Saturation, float Jitter, Unicolour Text,
        Unicolour Background, ColorEncoding Encoding, HashSeed Seed, float FollowEdges = 0f, Option<float> Aspect = default) : Tiling;
}
