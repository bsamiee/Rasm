using System.Drawing;
using System.Runtime.InteropServices;
using AppKit;
using CoreGraphics;
using CoreImage;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Painting;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;
using Rasm.Traversals;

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
}

internal static class CoreImageRendering {
    private const int ClusterPasses = 20;
    private const long ClusterVisits = 1L << 30;

    private static readonly Option<int> s_clusters = Clusters();

    private static readonly HeldResource<CGColorSpace> s_linear = new(static () => Optional(CGColorSpace.CreateWithName(CGColorSpaceNames.ExtendedLinearSrgb))
        .ToFin(Fault.Of(ImagingReason.Unsupported, nameof(CGColorSpaceNames.ExtendedLinearSrgb))));

    private static readonly HeldResource<NSDictionary<NSString, NSObject>> s_tags = new(static () => s_linear.Value.Map(static space => {
        using NSDictionary tags = new CIImageInitializationOptions { ColorSpace = space }.Dictionary;
        return NSDictionary<NSString, NSObject>.FromObjectsAndKeys(tags.Values, tags.Keys, (nint)tags.Count);
    }));

    private static Option<int> Clusters() {
        using CIKMeans filter = new();
        return from count in Optional(filter.Attributes[CIFilterInputKey.Count] as NSDictionary)
               from most in Optional(count[CIFilterAttributes.Max] as NSNumber)
               select most.Int32Value;
    }

    // --- [PALETTES]

    internal static IO<Unit> Palettized(CommandScope scope, Palettized palette, Option<KernelDispatch> dither, MPSImage input, MPSImage destination)
        => (from extent in input.Colored
            from entries in palette.Source switch {
                PaletteSource.Reduced reduced => Reduce(scope, input, extent, reduced.Count),
                PaletteSource.Mapped mapped => scope.Image(mapped.Lights),
            }
            let colors = (long)entries.Width * (long)entries.Height
            from held in IO.lift(Fault.Unless(colors <= (long)(dither.Exists(static held => held.Collective.IsSome) ? Palette_limit.cached : Palette_limit.entries), ImagingReason.Range, colors))
            from written in dither.Match(
                Some: dispatch => scope.Dispatch(dispatch with {
                    WorkUnits = dispatch.WorkUnits + colors * dispatch.Block.Width * dispatch.Block.Height,
                }, destination, [input, entries]),
                None: () => Textured(entries.Texture)
                    .Bind(entriesImage => Filter(scope, input, destination, (UInt128)colors,
                        image => new CIPalettize { InputImage = image, PaletteImage = entriesImage, Perceptual = false })))
            select written).Bracket();

    internal static IO<(MPSImage Colors, PixelExtent Extent, MPSImage Means)> ClusterMeans(
        CommandScope scope, MPSImage input, PixelExtent covered, Sample_region region, int count, bool stored)
        => from strip in IO.lift(PixelExtent.Validated(count, 1))
           from taken in scope.Scratch(covered)
           from seeds in scope.Scratch(strip)
           from means in scope.Scratch(strip)
           from filled in scope.Dispatch(new Color_samples { region = region, stored = stored.Flag }, taken, [input])
           let samples = long.Min(long.Max(count * (long)Palette_limit.cluster_samples, ClusterVisits / ((long)ClusterPasses * count)),
               count <= (int)Palette_limit.clusters ? (long)Palette_limit.cluster_turns * (long)Palette_limit.cluster_threads : long.MaxValue)
           from extent in IO.lift(() => (long)covered.Width * covered.Height <= samples ? covered : Sampled(covered, (int)samples))
           from colors in extent == covered ? IO.pure<MPSImage>(taken)
               : scope.Scratch(extent).Bind(image => Filtering.Encode(scope, new ImageFilter.Scale(extent, Sampling.Nearest), taken, image).Map(_ => (MPSImage)image))
           from picked in scope.Execute(new LevelPicks(extent, count), [colors], [seeds])
           from clustered in stored && count <= (int)Palette_limit.clusters
               ? scope.Dispatch(Parameters.Of((uint)ClusterPasses).Called("palette_centroids") with {
                   Collective = Some(ThreadgroupShape.AtMost(nint.MaxValue)),
                   Block = (count, 1),
                   WorkUnits = (long)ClusterPasses * extent.Width * extent.Height * count,
               }, means, [colors, seeds])
               : s_clusters.Exists(most => count <= most)
                   ? Textured(seeds.Texture).Bind(centers => Filter(scope, colors, means, (UInt128)count, image => new CIKMeans {
                       InputImage = image, InputExtent = new CGRect(0, 0, extent.Width, extent.Height), InputCount = count,
                       InputPasses = ClusterPasses, Perceptual = false, Means = centers,
                   }))
                   : Cluster(scope, colors, extent, seeds, count, means)
           select (colors, extent, (MPSImage)means);

    private static IO<MPSImage> Reduce(CommandScope scope, MPSImage input, PixelExtent extent, int count) {
        long samples = count * (long)Palette_limit.cluster_samples;
        long pixels = (long)extent.Width * extent.Height;
        return from strip in IO.lift(PixelExtent.Validated(count, 1))
               from coarse in IO.lift(() => pixels <= samples ? extent : Sampled(extent, (int)samples))
               from sampled in Resampling.Bilinear(scope, input, coarse)
               from clustered in ClusterMeans(scope, sampled, coarse, Statistics.Region(coarse), count, stored: true)
               from entries in scope.Scratch(strip)
               from occupied in scope.Execute(new OccupiedMeans(count), [clustered.Means], [entries])
               select (MPSImage)entries;
    }

    private static Fin<PixelExtent> Sampled(PixelExtent extent, int samples) {
        double across = double.Sqrt(samples * ((double)extent.Width / extent.Height));
        int width = int.Clamp((int)double.Round(across, MidpointRounding.ToEven), 1, int.Min(extent.Width, samples));
        return PixelExtent.Validated(width, int.Min(extent.Height, samples / width));
    }

    internal static KernelDispatch Labels(int count) => Parameters.Of(new imaging_palette { count = (uint)count }).Called("imaging_palette_labels") with { WorkUnits = count };

    private static IO<Unit> Cluster(CommandScope scope, MPSImage colors, PixelExtent extent, MPSTemporaryImage seeds, int count, MPSImage means)
        => from moments in IO.lift(PixelExtent.Validated(count, 2))
           from labels in scope.Scratch(extent)
           from settled in Range(0, ClusterPasses).FoldM(seeds, (prior, _) => scope.Chain(moments, prior, (current, next) =>
               scope.Dispatch(Labels(count), labels, [colors, current]).Bind(_ => scope.Execute(new ClusterMoments(extent, count), [colors, labels], [next]))))
           from copied in scope.Copy(means, [(settled, new Rectangle(0, 0, count, 1), Point.Empty)])
           select copied;

    // --- [GLYPHS]

    internal static IO<Unit> Glyphs(CommandScope scope, Tiling.Glyphs field, MPSImage destination) {
        int side = field.Side;
        int rows = field.Extent.Height / side;
        Seq<(int Index, string Item)> ink = toSeq(field.Elements.Index()).Filter(static held => !string.IsNullOrWhiteSpace(held.Item)).Strict();
        return Fitted(field.Font, ink.Map(static held => held.Item), side).Using(
            font => from tiles in ink.MapM(held => Tile(held.Item, font, new Point(held.Index % field.Columns, rows - 1 - held.Index / field.Columns), side))
                    from atlas in tiles.FoldM(CIImage.ClearImage, static (atlas, tile) => use(() => tile.CreateByCompositingOverImage(atlas)))
                    from written in Render(scope, atlas, destination, nameof(CIAttributedTextImageGenerator), default, flipped: true)
                    select written,
            static font => IO.lift(font.Dispose));
    }

    private static IO<NSFont> Fitted(Option<string> font, Seq<string> elements, int side)
        => from sizes in IO.lift(() => GlyphFonts.Open(font, side)).Using(
               nominal => elements.MapM(element => use(() => new NSAttributedString(element, new NSStringAttributes { Font = nominal })).Map(static text => text.GetSize())),
               static nominal => IO.lift(nominal.Dispose))
           let most = sizes.Fold((Width: 1d, Height: 1d), static (held, size) => (double.Max(held.Width, size.Width), double.Max(held.Height, size.Height)))
           from fitted in IO.lift(() => GlyphFonts.Open(font, (NFloat)(side * double.Min(side / most.Width, side / most.Height))))
           select fitted;

    private static IO<CIImage> Tile(string element, NSFont font, Point cell, int side)
        => from text in use(() => new NSAttributedString(element, new NSStringAttributes { Font = font, ForegroundColor = NSColor.White }))
           from generator in use(() => new CIAttributedTextImageGenerator { Text = text, ScaleFactor = 1f, Padding = 0f })
           from image in Output(generator, element)
           from placed in use(() => image.ImageByApplyingTransform(CGAffineTransform.MakeTranslation(
               (NFloat)((double)cell.X * side + double.Round((side - image.Extent.Width) / 2d, MidpointRounding.ToEven) - image.Extent.X),
               (NFloat)((double)cell.Y * side + double.Round((side - image.Extent.Height) / 2d, MidpointRounding.ToEven) - image.Extent.Y))))
           from tile in use(() => placed.ImageByCroppingToRect(new CGRect((double)cell.X * side, (double)cell.Y * side, side, side)))
           select tile;

    // --- [RENDERING]

    internal static Fin<CIContext> Context(IMTLCommandQueue queue)
        => s_linear.Value.Map(space => {
            using NSAutoreleasePool pool = new();
            using NSDictionary options = new CIContextOptions {
                WorkingColorSpace = space, OutputColorSpace = space, WorkingFormatField = (CIFormat?)CIFormat.Rgbaf.GetConstant(), CacheIntermediates = false,
            }.Dictionary;
            using NSDictionary<NSString, NSObject> settings = NSDictionary<NSString, NSObject>.FromObjectsAndKeys(options.Values, options.Keys, (nint)options.Count);
            return CIContext.Create(queue, settings);
        });

    internal static IO<CIImage> Textured(IMTLTexture texture)
        => use(IO.lift(() => s_tags.Value.Bind(tags => Optional(CIImage.FromMetalTexture(texture, tags)).ToFin(Fault.Of(MetalReason.Refused, texture.PixelFormat)))));

    internal static IO<Unit> Canny(Target target, ImageFilter.Canny settings)
        => IO.lift(Fault.Unless(
                settings.Low is >= 0f and <= 1f && settings.High >= settings.Low && settings.High <= 1f
                    && settings.Sigma.ForAll(static sigma => sigma is >= 0f and <= ImageFilter.Canny.GreatestSigma) && settings.HysteresisPasses.ForAll(static passes => passes is >= 0 and <= ImageFilter.Canny.MostHysteresisPasses),
                ImagingReason.Range, settings))
            .Bind(_ => Filter(target.Scope, target.Source, target.Destination, long.CreateSaturating(
                (double)target.Extent.Width * target.Extent.Height * (16d + 12d * settings.Sigma.IfNone(0f) + settings.HysteresisPasses.IfNone(1))), image => {
                    CICannyEdgeDetector filter = new() {
                        InputImage = image, ThresholdLow = settings.Low, ThresholdHigh = settings.High, Perceptual = settings.Perceptual,
                    };
                    settings.Sigma.Iter(sigma => filter.GaussianSigma = sigma);
                    settings.HysteresisPasses.Iter(passes => filter.HysteresisPasses = passes);
                    return filter;
                })).Bracket();

    private static IO<Unit> Filter(CommandScope scope, MPSImage source, MPSImage destination, UInt128 settings, Func<CIImage, CIFilter> create)
        => from image in Textured(source.Texture)
           from filter in use(() => create(image))
           from output in Output(filter, filter.Name)
           from rendered in Render(scope, output, destination, filter.Name, settings, flipped: false)
           select rendered;

    private static IO<CIImage> Output(CIFilter filter, object subject) => use(IO.lift(() => Optional(filter.OutputImage).ToFin(Fault.Of(MetalReason.Refused, subject))));

    private static IO<Unit> Render(CommandScope scope, CIImage image, MPSImage destination, string operation, UInt128 settings, bool flipped)
        => from extent in destination.Colored
           from context in IO.lift(scope.Renderer.Context.Value)
           from counted in IO.lift(() => scope.Stream.Settled().Spent(new WorkKey(operation, settings), (double)extent.Width * extent.Height))
           let root = scope.Stream.RootCommandBuffer
           from target in use(() => new CIRenderDestination(destination.Texture, root) {
               AlphaMode = CIRenderDestinationAlphaMode.Premultiplied, ColorSpace = null, Clamped = false, Dithered = false, Flipped = flipped,
           })
           from task in use(IO.lift(() => PipelineCache.Refused(
               context.StartTaskToRender(image, new CGRect(0, 0, extent.Width, extent.Height), target, CGPoint.Empty, out NSError? error),
               error, (extent.Width, extent.Height))))
           select unit;
}
