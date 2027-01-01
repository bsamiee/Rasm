using System.Buffers.Binary;
using System.Runtime.CompilerServices;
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
using Rasm.Traversals;
using UniformTypeIdentifiers;

namespace Rasm.Imaging.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos26.0")]
internal static class AppleMovies {
    private sealed record Movie(AVAssetImageGenerator Reader, double Start, double Rate, int Count, FileMetadata Metadata);

    private const double SteadyWithin = 0.005d;

    internal static Seq<string> Extensions { get; } = toSeq(AVUrlAsset.AudiovisualContentTypes).Filter(static type => type.ConformsTo(UTTypes.Movie))
        .Choose(static type => Optional(type.PreferredFilenameExtension)).Map(static extension => $".{extension}").Strict();

    internal static IO<PictureSequence> Open(string path)
        => IO.liftAsync(environment => Task.Run(() => Opened(path), environment.Token)).Bind(IO.lift).Transferring(
            movie => Decoded(movie, 0, path).Map(first => Clip.Sequenced(first.Extent, movie.Rate, movie.Count, movie.Metadata,
                _ => path, index => Decoded(movie, index, path).Map(static frame => (PixelReader)frame))),
            static movie => IO.lift(movie.Reader.Dispose));

    private static FileMetadata Stated(CMFormatDescription format) {
        return RasterFiles.Stated(new RasterMetadata {
            CodePoints = Try.lift(() => new ColorCodePoints(
                (byte)CVImageBuffer.GetCodePoint(CVImageBufferColorPrimariesExtensions.GetValue(format.GetExtension(CMFormatDescriptionExtensionKeys.ColorPrimaries) as NSString)),
                (byte)CVImageBuffer.GetCodePoint(CVImageBufferTransferFunctionExtensions.GetValue(format.GetExtension(CMFormatDescriptionExtensionKeys.TransferFunction) as NSString)),
                MatrixCoefficients: 0, FullRange: true)).Run().ToOption().ToNullable(),
            Hdr = Levels(Bytes(CMFormatDescriptionExtensionKeys.ContentLightLevelInfo), Bytes(CMFormatDescriptionExtensionKeys.MasteringDisplayColorVolume)),
        });

        byte[] Bytes(NSString key) => (format.GetExtension(key) as NSData)?.ToArray() ?? [];
    }

    private static HdrMetadata Levels(ReadOnlySpan<byte> content, ReadOnlySpan<byte> display) {
        HdrMetadata levels = content.Length < 2 * sizeof(ushort) ? new() : new() {
            MaxContentLightLevel = BinaryPrimitives.ReadUInt16BigEndian(content), MaxFrameAverageLightLevel = BinaryPrimitives.ReadUInt16BigEndian(content[sizeof(ushort)..]),
        };
        return display.Length < 8 * sizeof(ushort) + 2 * sizeof(uint) ? levels : levels with {
            MasteringPrimaries = new(Point(display[8..]), Point(display), Point(display[4..]), Point(display[12..])),
            MasteringMaxLuminance = BinaryPrimitives.ReadUInt32BigEndian(display[16..]) / 10_000d,
            MasteringMinLuminance = BinaryPrimitives.ReadUInt32BigEndian(display[20..]) / 10_000d,
        };

        static Chromaticity Point(ReadOnlySpan<byte> at) => new(BinaryPrimitives.ReadUInt16BigEndian(at) / 50_000d, BinaryPrimitives.ReadUInt16BigEndian(at[sizeof(ushort)..]) / 50_000d);
    }

    private static Fin<Movie> Opened(string path)
        => Try.lift(() => {
            using NSUrl address = NSUrl.FromFilename(path);
            AVUrlAssetOptions options = new() { PreferPreciseDurationAndTiming = true };
            using NSDictionary properties = options.Dictionary;
            using AVUrlAsset asset = AVUrlAsset.Create(address, options);
            return toSeq(asset.GetTracks(AVMediaTypes.Video)).Head.ToFin(Fault.Of(ImagingReason.UnknownFormat, path)).Map(track => {
                double shortest = 1d / track.MinFrameDuration.Seconds;
                double rate = double.Abs(shortest - track.NominalFrameRate) <= SteadyWithin * track.NominalFrameRate ? shortest : track.NominalFrameRate;
                CMTimeRange range = track.TimeRange;
                int count = int.Max(1, (int)double.Round(range.Duration.Seconds * rate, MidpointRounding.ToEven));
                FileMetadata metadata = toSeq(track.FormatDescriptions).Head.Map(Stated).IfNone(FileMetadata.Empty);
                return new Movie(new AVAssetImageGenerator(asset) {
                    AppliesPreferredTrackTransform = true, RequestedTimeToleranceBefore = CMTime.Zero, RequestedTimeToleranceAfter = CMTime.Zero,
                    DynamicRangePolicy = AVAssetImageGeneratorDynamicRangePolicy.DynamicRangePolicyMatchSource,
                }, range.Start.Seconds, rate, count, metadata);
            });
        }).Run();

    private static IO<PixelFrame> Decoded(Movie movie, int index, string path)
        => (from drawn in use(IO.liftAsync(async environment => {
            TaskCompletionSource<CGImage> made = new(TaskCreationOptions.RunContinuationsAsynchronously);
            CancellationToken token = environment.Token;
            await using ConfiguredAsyncDisposable cancelled = token.Register(() => ignore(made.TrySetCanceled(token))).ConfigureAwait(false);
            movie.Reader.GenerateCGImageAsynchronously(CMTime.FromSeconds(movie.Start + (index + 0.5d) / movie.Rate, (int)NodaTime.NodaConstants.NanosecondsPerSecond), (image, _, error) => {
                if (image is null) ignore(made.TrySetException(exception: Fault.Of(ImagingReason.Unreadable, (path, index, error?.LocalizedDescription)).ToErrorException()));
                else if (!made.TrySetResult(image)) image.Dispose();
                GC.KeepAlive(movie.Reader);
            });
            return await made.Task.ConfigureAwait(false);
        }))
            from image in use(() => new CIImage(drawn))
            from space in AppleColorSpaces.Of(ColorEncoding.LinearSrgb)
            from frame in image.ToFrame(new PixelContent.Colors(AlphaConvention.Associated, ColorEncoding.LinearSrgb), space)
            select frame).Bracket();
}
