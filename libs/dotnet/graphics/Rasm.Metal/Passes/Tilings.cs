using Rasm.Imaging;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using Rasm.Imaging.Procedural;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;
using static Rasm.Metal.Pipelines.KernelPrograms;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Tilings {
    private static readonly SortOrder s_byInk = SortOrder.Keyed.Validated(0, @descending: false).ThrowIfFail();

    internal static Fin<Work> Encode(Tiling field, PixelExtent extent)
        => field switch {
            Tiling.CellMeans means => Work.Draw((Means: means, Extent: extent), new TensorImage(extent),
                static (scope, state, destination) => (
                    from source in scope.Image(state.Means.Input)
                    from size in IO.lift(source.Dimensions)
                    from strip in IO.lift(PixelExtent.Validated(state.Extent.Width, size.Height))
                    from rows in scope.Scratch(strip)
                    from across in scope.Dispatch(Named(state.Means), rows, [source], Resampling.FootprintReads(size, strip))
                    from averaged in scope.Dispatch(Named(state.Means), destination, [rows], Resampling.FootprintReads(strip, state.Extent))
                    select averaged).Bracket()),
            Tiling.MosaicCells mosaic =>
                from means in Tiling.CellMeans.Fit(mosaic.Input, extent, mosaic.Cell, mosaic.Cell)
                select (Work)new Work.Kernel(
                    Parameters.Of(mosaic.Finish()).Called(mosaic),
                    [mosaic.Input, means, ColorKernels.Table(mosaic.Encoding, mosaic.GroutColor)]),
            Tiling.MosaicSites mosaic => Sites(mosaic, extent),
            Tiling.GlyphTiles tiles =>
                from aspect in tiles.Aspect.Match(
                    Some: static ratio => ratio,
                    None: () => GlyphFonts.Open(tiles.Atlas.Font, 1).Map(static font => {
                        using AppKit.NSFont face = font;
                        return (float)(face.MaximumAdvancement.Width / (face.Ascender - face.Descender + face.Leading));
                    }))
                from means in Tiling.CellMeans.Fit(tiles.Input, extent, tiles.Atlas.Cell * aspect, tiles.Atlas.Cell)
                let atlas = new Picture.Generated(tiles.Atlas.Extent, tiles.Atlas)
                from atlasMeans in Tiling.CellMeans.Fit(atlas, atlas.Extent, tiles.Atlas.Side, tiles.Atlas.Side)
                from ranks in PixelExtent.Validated(tiles.Atlas.Elements.Count, 1)
                let alignment = new Picture.Kernel(new PixelKernel<Glyph_alignment>(new Glyph_alignment {
                    luminance = tiles.Encoding.Gamut.Luminance, follow = tiles.FollowEdges,
                }), [means], means.Extent)
                select (Work)Dispatch(
                    bind => new Glyph_tiles {
                        luminance = tiles.Encoding.Gamut.Luminance,
                        coloring = tiles.Coloring.Map(input: Glyph_coloring_code.input, text: Glyph_coloring_code.text, perCell: Glyph_coloring_code.per_cell),
                        saturation = tiles.Saturation, jitter = tiles.Jitter, side = (uint)tiles.Atlas.Side,
                        seed = tiles.Seed.Parameters(), alignment = tiles.FollowEdges > 0f ? bind(alignment) : default,
                    },
                    [
                        tiles.Input, atlas, means, new Picture.Sorted(new Picture.Kernel(Unary("glyph_inks"), [atlasMeans], ranks), s_byInk),
                        ColorKernels.Table(tiles.Encoding, tiles.Text, tiles.Background),
                    ]),
            Tiling.Glyphs glyphs => Fault.Unless(extent == glyphs.Extent, MetalReason.Mismatch, (extent, glyphs.Extent))
                .Map(_ => Work.Draw(glyphs, new TensorImage(glyphs.Extent), CoreImageRendering.Glyphs)),
        };

    private static Fin<Work> Sites(Tiling.MosaicSites mosaic, PixelExtent extent) {
        Mosaic_sites parameters = new() {
            pitch = mosaic.Pitch, cells = mosaic.Sites.Parameters(), seed = mosaic.Seed.Parameters(),
            finish = mosaic.Finish(),
        };
        return (mosaic.Sites switch {
            NoiseBasis.Voronoi { Noise: { Smoothness: 0f, Octaves.Detail: 0f } sites }
                when mosaic.Pitch >= 1f && sites.Dimensions == NoiseDimensions.Two && sites.Feature == VoronoiFeature.F1 => SiteMeans(sites),
            NoiseBasis.Perlin or NoiseBasis.Voronoi or NoiseBasis.Gabor or NoiseBasis.Magic or NoiseBasis.Wave or NoiseBasis.White or NoiseBasis.Shard =>
                Tiling.CellMeans.Fit(mosaic.Input, extent, mosaic.Pitch, mosaic.Pitch).Map(static mean => (Mean: (Picture)mean, Search: 1L)),
        }).Map<Work>(averages => Dispatch(parameters, [mosaic.Input, averages.Mean, ColorKernels.Table(mosaic.Encoding, mosaic.GroutColor)], averages.Search));

        Fin<(Picture Mean, long Search)> SiteMeans(VoronoiNoise sites) {
            double reach = sites.NearestSiteReach;
            int margin = (int)double.Ceiling(reach + sites.Randomness) + 1;
            long searchSide = (long)double.Ceiling(2d * reach + sites.Randomness) + 1L;
            long search = sites.Randomness is 0f ? 1L : 9L + searchSide * searchSide;
            double finePitch = mosaic.Pitch / 4d;
            return from grid in PixelExtent.Validated(Count(extent.Width), Count(extent.Height))
                   from fine in Tiling.CellMeans.Fit(mosaic.Input, extent, finePitch, finePitch)
                   let samples = Samples(fine.Extent.Width, extent.Width) * Samples(fine.Extent.Height, extent.Height)
                   select ((Picture)new Picture.Kernel(new PixelKernel<Mosaic_sites>(parameters) with { Entry = "mosaic_site_means", Taps = samples * (4L + search) },
                       [mosaic.Input, fine.Extent == extent ? mosaic.Input : fine], grid), 3L + search);

            int Count(int pixels) => (int)float.Ceiling(1f / (mosaic.Pitch / pixels)) + 2 * margin;

            long Samples(int fine, int pixels) => long.Clamp((long)double.Ceiling(2d * reach * mosaic.Pitch / pixels * fine), 1L, 10L);
        }
    }
}
