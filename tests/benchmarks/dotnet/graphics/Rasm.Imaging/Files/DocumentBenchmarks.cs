using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Benchmarks.Files;

// --- [BENCHMARKS] ----------------------------------------------------------------------

public class DocumentBenchmarks : CodecBenchmarks<PictureFile.Document, PictureFile.Document> {
    public static Seq<OutputDepth> Depths => PictureFile.Document.Depths.Filter(static depth => depth.Bits > OutputDepth.UInt8.Bits);

    [Params(PictureSize.Proxy480, PictureSize.FullHd)]
    public PictureSize Size { get; init; }

    [Params(2, 8)]
    public int Layers { get; init; }

    [ParamsSource(nameof(Depths))]
    public OutputDepth Depth { get; init; } = OutputDepth.UInt16;

    private protected override PictureFile.Document Image {
        get {
            PixelExtent extent = Plates.Extent(Size);
            ColorEncoding encoding = Depth.Levels.IsSome ? ColorEncoding.Srgb : ColorEncoding.Linear(Gamut.Acescg);
            PixelContent.Colors content = new(AlphaConvention.Straight, encoding);
            Seq<PixelFrame> plates = toSeq(Range(0, Layers)).Map(index => Plates.Hdr(extent, content, index)).Strict();
            Seq<DocumentLayer> layers = plates.Map(DocumentLayer (plate, index) => new DocumentLayer.Raster(
                string.Create(CultureInfo.InvariantCulture, $"layer-{index:D2}"), plate, BlendingMode.Normal, Opacity: 1f, Visible: index is 0) {
                Mask = index > 0 ? Some<PixelReader>(plates[index - 1]) : None,
            }).Strict();
            return PictureFile.Document.From(Depth, layers, (_, _) => IO.pure(plates[0])).Run();
        }
    }

    [Benchmark]
    public override PictureFile.Document Read() => PictureFile.Document.Read(SavedPath).Run();

    private protected override void Validate(PictureFile.Document image, PictureFile.Document decoded)
        => DigestValidator.Require(nameof(Read), decoded.Depth == image.Depth && Holds(Cut(image.Merged), Cut(decoded.Merged), image.Depth)
            && decoded.Layers.Count == image.Layers.Count && image.Layers.Zip(decoded.Layers).ForAll(pair =>
                pair is (DocumentLayer.Raster source, DocumentLayer.Raster stored)
                && string.Equals(source.Name, stored.Name, StringComparison.Ordinal) && source.Visible == stored.Visible
                && source.Mode == stored.Mode && source.Opacity == stored.Opacity
                && Holds(Cut(source.Pixels), Cut(stored.Pixels), image.Depth)
                && source.Mask.Match(Some: mask => stored.Mask.Exists(plane => Holds(Cut(mask), Cut(plane), image.Depth, mask: true)), None: () => stored.Mask.IsNone)));

    private protected override ulong Digest(PictureFile.Document document)
        => DigestValidator.HashSpan([
            DigestValidator.HashSpan(Cut(document.Merged).Block),
            .. toSeq(document.Layers.OfType<DocumentLayer.Raster>()).Bind(static raster =>
                DigestValidator.HashSpan(Cut(raster.Pixels).Block).Cons(raster.Mask.Map(static mask => DigestValidator.HashSpan(Cut(mask).Block)).ToSeq())),
        ]);

    private static PixelFrame Cut(PixelReader pixels) => pixels.Cut().Run();
}
