using System.ComponentModel;
using System.Runtime.Versioning;
using AVFoundation;
using CoreGraphics;
using CoreImage;
using CoreMedia;
using CoreVideo;
using Egami.Colors;
using Egami.Metadata;
using Foundation;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using UniformTypeIdentifiers;

namespace Rasm.Imaging.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos26.0")]
internal static class AppleMovies {
    private sealed record Movie(AVAssetImageGenerator Reader, double Start, double Rate, int Count, FileMetadata Metadata);

    private const int TicksPerSecond = 1_000_000_000;
    private const double SteadyWithin = 0.005d;

    private static readonly ColorEncoding s_light = ColorEncoding.Linear(Gamut.StandardRgb);

    internal static Seq<string> Extensions { get; } = toSeq(AVUrlAsset.AudiovisualContentTypes).Filter(static type => type.ConformsTo(UTTypes.Movie))
        .Choose(static type => Optional(type.PreferredFilenameExtension)).Map(static extension => $".{extension}").Strict();

    internal static IO<PictureSequence> Open(string path)
        => from movie in IO.liftAsync(environment => Task.Run(() => Opened(path), environment.Token)).Bind(IO.lift)
           from first in Decoded(movie, 0, path)
           select Clip.Sequenced(first.Extent, movie.Rate, movie.Count, movie.Metadata, _ => path, index => Decoded(movie, index, path).Map(static frame => (PixelStream)frame));

    [Description("Light levels of a movie, which its container states in the bytes HEIF has for them")]
    private static FileMetadata Stated(CMFormatDescription format) {
        return RasterFiles.Stated(new RasterMetadata {
            CodePoints = Try.lift(() => new ColorCodePoints(
                (byte)CVImageBuffer.GetCodePoint(CVImageBufferColorPrimariesExtensions.GetValue(format.GetExtension(CMFormatDescriptionExtensionKeys.ColorPrimaries) as NSString)),
                (byte)CVImageBuffer.GetCodePoint(CVImageBufferTransferFunctionExtensions.GetValue(format.GetExtension(CMFormatDescriptionExtensionKeys.TransferFunction) as NSString)),
                MatrixCoefficients: 0, FullRange: true)).Run().ToOption().ToNullable(),
            Hdr = HeifFiles.Levels(Bytes(CMFormatDescriptionExtensionKeys.ContentLightLevelInfo), Bytes(CMFormatDescriptionExtensionKeys.MasteringDisplayColorVolume)),
        });

        byte[] Bytes(NSString key) => (format.GetExtension(key) as NSData)?.ToArray() ?? [];
    }

    private static Fin<Movie> Opened(string path)
        => Try.lift(() => {
            using NSUrl address = NSUrl.FromFilename(path);
            using AVUrlAsset asset = AVUrlAsset.FromUrl(address, new AVUrlAssetOptions { PreferPreciseDurationAndTiming = true });
            return toSeq(asset.GetTracks(AVMediaTypes.Video)).Head.ToFin(Fault.Of(ImagingReason.UnknownFormat, path)).Map(track => {
                double shortest = 1d / track.MinFrameDuration.Seconds;
                double rate = double.Abs(shortest - track.NominalFrameRate) <= SteadyWithin * track.NominalFrameRate ? shortest : track.NominalFrameRate;
                return new Movie(new AVAssetImageGenerator(asset) {
                    AppliesPreferredTrackTransform = true, RequestedTimeToleranceBefore = CMTime.Zero, RequestedTimeToleranceAfter = CMTime.Zero,
                    DynamicRangePolicy = AVAssetImageGeneratorDynamicRangePolicy.DynamicRangePolicyMatchSource,
                }, track.TimeRange.Start.Seconds, rate, int.Max(1, (int)double.Round(track.TimeRange.Duration.Seconds * rate)),
                    toSeq(track.FormatDescriptions).Head.Map(Stated).IfNone(FileMetadata.Empty));
            });
        }).Run().Flatten();

    private static IO<PixelFrame> Decoded(Movie movie, int index, string path)
        => (from drawn in use(IO.liftAsync(environment => {
            TaskCompletionSource<CGImage> made = new(TaskCreationOptions.RunContinuationsAsynchronously);
            movie.Reader.GenerateCGImageAsynchronously(CMTime.FromSeconds(movie.Start + (index + 0.5d) / movie.Rate, TicksPerSecond), (image, _, error) => ignore(image is not null
                ? made.TrySetResult(image) : made.TrySetException(Fault.Of(ImagingReason.Unreadable, (path, index, error?.LocalizedDescription)).ToErrorException())));
            return made.Task.WaitAsync(environment.Token);
        }))
            from image in use(() => new CIImage(drawn))
            from space in use(IO.lift(static () => AppleColorSpaces.Of(s_light)))
            from frame in image.ToFrame(new PixelContent.Colors(AlphaConvention.Associated, s_light), space)
            select frame).Bracket();
}
