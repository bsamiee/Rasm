using System.ComponentModel.DataAnnotations;
using System.Globalization;
using System.IO.Hashing;
using Rasm.Editing.Properties;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Storage.Digests;

namespace Rasm.Imaging.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Clip(string Source) : IDomains<Clip> {
    public const double PicturesPerSecond = 24d;

    public static Seq<DomainRule<Clip>> Domains { get; } = [
        DomainRule.Of(static (Clip state) => state.Source, static _ => EffectFiles.Picture with { Kinds = EffectFiles.Picture.Kinds.Add(("Movie", Movies)) }),
    ];

    public EffectClock Clock { get; init; } = EffectClock.Default;

    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public Option<double> Rate { get; init; }

    public WrapMode Ending { get; init; } = WrapMode.Clamp;

    private static Seq<string> Movies => OperatingSystem.IsMacOSVersionAtLeast(26) ? AppleMovies.Extensions : [];

    // --- [TIMES]

    internal Option<(int Index, double Since, double Pace)> At(EffectContext context, PictureSequence held) {
        double place = Clock.At(context).Held.TotalSeconds * held.Rate + 1e-6d;
        double count = held.Count.Map(static count => (double)count).IfNone(double.PositiveInfinity);
        double pace = Clock.Hold.IsSome ? 0d : Clock.Pace;
        return (place >= 0d && place < count, Ending) switch {
            (true, _) => Showing(place, pace),
            (_, WrapMode.TransparentBlack) => None,
            (_, WrapMode.Periodic) => Showing(place - count * double.Floor(place / count), pace),
            (_, WrapMode.Mirror) when place - 2d * count * double.Floor(place / (2d * count)) is var turn
                => turn < count ? Showing(turn, pace) : Showing(double.BitDecrement(2d * count - turn), -pace),
            _ => Showing(place < 0d ? 0d : count - 1d, pace: 0d),
        };

        (int Index, double Since, double Pace) Showing(double at, double pace) => ((int)at, (at - double.Floor(at)) / held.Rate, pace);
    }

    internal Option<(Picture Vectors, shading_motion_field Field, float Pace)> Motion(EffectContext context, PictureSequence held)
        => held.Count == Some(1) ? None : At(context, held).Map(shown => {
            int other = shown.Index is 0 ? 1 : shown.Index - 1;
            return ((Picture)new Picture.Generated(held.Extent, new OpticalFlow(held.Picture(shown.Index), held.Picture(other), FlowSettings.Default)),
                ShadingTypes.shading_motion_field_displacement((float)((other - shown.Index) / held.Rate)) with { moment = -(float)shown.Since, fit = shading_picture_fit.covering }, (float)shown.Pace);
        });

    // --- [READING]

    public IO<FileMetadata> Metadata()
        => OperatingSystem.IsMacOSVersionAtLeast(26) && Movies.Exists(extension => extension.Equals(Path.GetExtension(Source), StringComparison.OrdinalIgnoreCase))
            ? AppleMovies.Metadata(Source)
            : PictureFile.Metadata(Source);

    internal static IO<PictureSequence> Open(string path)
        => OperatingSystem.IsMacOSVersionAtLeast(26) && Movies.Exists(extension => extension.Equals(Path.GetExtension(path), StringComparison.OrdinalIgnoreCase))
            ? AppleMovies.Open(path)
            : from files in IO.lift(() => Numbered(path))
              from first in PictureFile.Open(files.File(0), static image => image.Pixels(new()).Map(pixels => (pixels.Extent, image.Metadata)))
              select Sequenced(first.Extent, PicturesPerSecond, files.Count, first.Metadata, files.File, index => PictureFile.Streamed(files.File(index), new()));

    internal static PictureSequence Sequenced(PixelExtent extent, double rate, int count, FileMetadata metadata, Func<int, string> file, Func<int, IO<PixelReader>> opened,
        PixelContent.Colors? content = null) {
        PixelContent.Colors colors = content ?? new(AlphaConvention.Associated, ColorEncoding.LinearSrgb);
        ColorEncoding encoding = colors.Stated.IfNone(ColorEncoding.LinearSrgb);
        return new(extent, rate, index => {
            string path = file(index);
            UInt128 key = new XxHash128().Integer(new ImageLocation(path).Digest(new())).Integer(index).GetCurrentHashAsUInt128();
            IO<PixelReader> image = from pixels in opened(index)
                                    from sized in IO.lift(Fault.Unless(pixels.Extent == extent, ImagingReason.Mismatch, (path, pixels.Extent, extent)))
                                    let converted = pixels.Converted(encoding)
                                    select content is null ? converted : converted.As(colors);
            return new Picture.Image(new PixelSource.Deferred(key, colors, image));
        }) { Count = count, Metadata = metadata };
    }

    private static (int Count, Func<int, string> File) Numbered(string path) {
        string stem = Path.GetFileNameWithoutExtension(path);
        int start = stem.AsSpan().LastIndexOfAnyExceptInRange('0', '9') + 1;
        Map<int, string> frames = start < stem.Length && Path.GetDirectoryName(Path.GetFullPath(path)) is { } folder
            ? Map<int, string>().AddOrUpdateRange(toSeq(Directory.EnumerateFiles(folder, $"*{Path.GetExtension(path)}")).Choose(Number))
            : [];
        return (from first in frames.Min
                from last in frames.Max
                select (checked(last.Key - first.Key + 1), (Func<int, string>)(index => frames.FindExactOrPredecessor(first.Key + index).Map(static row => row.Value).IfNone(first.Value))))
            .IfNone((1, _ => path));

        Option<(int, string)> Number(string file) {
            ReadOnlySpan<char> name = Path.GetFileNameWithoutExtension(file.AsSpan());
            return name.StartsWith(stem.AsSpan(0, start), StringComparison.Ordinal)
                && int.TryParse(name[start..], NumberStyles.None, CultureInfo.InvariantCulture, out int number) ? Some((number, file)) : None;
        }
    }
}
