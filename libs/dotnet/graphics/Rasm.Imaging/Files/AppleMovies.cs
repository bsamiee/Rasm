using System.Runtime.Versioning;
using AVFoundation;
using CoreGraphics;
using CoreImage;
using CoreMedia;
using Foundation;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using UniformTypeIdentifiers;

namespace Rasm.Imaging.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos26.0")]
internal static class AppleMovies {
    private const int TicksPerSecond = 1_000_000_000;
    private const double SteadyWithin = 0.005d;

    private static readonly ColorEncoding s_light = ColorEncoding.Linear(Gamut.StandardRgb);

    internal static Seq<string> Extensions { get; } = toSeq(AVUrlAsset.AudiovisualContentTypes).Filter(static type => type.ConformsTo(UTTypes.Movie))
        .Choose(static type => Optional(type.PreferredFilenameExtension)).Map(static extension => $".{extension}").Strict();

    internal static IO<PictureSequence> Open(string path)
        => from movie in IO.liftAsync(environment => Task.Run(() => Opened(path), environment.Token)).Bind(IO.lift)
           from first in Decoded(movie, 0, path)
           select Clip.Sequenced(first.Extent, movie.Rate, movie.Count, _ => path, index => Decoded(movie, index, path).Map(static frame => (PixelStream)frame));

    private static Fin<(AVAssetImageGenerator Reader, double Start, double Rate, int Count)> Opened(string path)
        => Try.lift(() => {
            using NSUrl address = NSUrl.FromFilename(path);
            using AVUrlAsset asset = AVUrlAsset.FromUrl(address, new AVUrlAssetOptions { PreferPreciseDurationAndTiming = true });
            return toSeq(asset.GetTracks(AVMediaTypes.Video)).Head.ToFin(Fault.Of(ImagingReason.UnknownFormat, path)).Map(track => {
                double shortest = 1d / track.MinFrameDuration.Seconds;
                double rate = double.Abs(shortest - track.NominalFrameRate) <= SteadyWithin * track.NominalFrameRate ? shortest : track.NominalFrameRate;
                return (Reader: new AVAssetImageGenerator(asset) {
                    AppliesPreferredTrackTransform = true, RequestedTimeToleranceBefore = CMTime.Zero, RequestedTimeToleranceAfter = CMTime.Zero,
                    DynamicRangePolicy = AVAssetImageGeneratorDynamicRangePolicy.DynamicRangePolicyMatchSource,
                }, Start: track.TimeRange.Start.Seconds, Rate: rate, Count: int.Max(1, (int)double.Round(track.TimeRange.Duration.Seconds * rate)));
            });
        }).Run().Flatten();

    private static IO<PixelFrame> Decoded((AVAssetImageGenerator Reader, double Start, double Rate, int Count) movie, int index, string path)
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
