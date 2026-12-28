using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Globalization;
using System.IO.Hashing;
using System.Runtime.Versioning;
using System.Text.RegularExpressions;
using Rasm.Editing.Properties;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Storage.Digests;

namespace Rasm.Imaging.Files;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A movie, or numbered pictures beside each other, with a time of its own")]
public sealed partial record Clip([property: Description("The movie, or any one of the numbered pictures")] string Path) : IDomains<Clip> {
    internal const double PicturesPerSecond = 24d;

    public static Seq<DomainRule<Clip>> Domains { get; } = [
        DomainRule.Of(static (Clip state) => state.Path, static _ => EffectFiles.Picture with { Kinds = EffectFiles.Picture.Kinds.Add(("Movie", Movies)) }),
    ];

    [Description("Time of the clip where the shot starts, and seconds of it that pass for each second of the shot. Below 0 it runs back")]
    public EffectClock Clock { get; init; } = EffectClock.Default;

    [Description("Pictures a second. Omit for the rate of the movie, or 24 for numbered pictures")]
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public Option<double> Rate { get; init; }

    [Description("What shows before its first picture and past its last")]
    public WrapMode Ending { get; init; } = WrapMode.Clamp;

    // --- [TIMES]

    [Description("Picture that shows, seconds from there back to when it began to show, and seconds of the clip that pass in a second. None where nothing shows")]
    internal Option<(int Index, double Since, double Pace)> At(EffectContext context, PictureSequence held) {
        double place = Clock.At(context).Held.TotalSeconds * held.Rate + 1e-6d;
        double count = held.Count.Map(static count => (double)count).IfNone(double.PositiveInfinity);
        double pace = Clock.Hold.IsSome ? 0d : Clock.Pace;
        return (place >= 0d && place < count, Ending) switch {
            (true, _) => Showing(place, pace),
            (_, var ending) when ending == WrapMode.TransparentBlack => None,
            (_, var ending) when ending == WrapMode.Periodic => Showing(place - count * double.Floor(place / count), pace),
            (_, var ending) when ending == WrapMode.Mirror && place - 2d * count * double.Floor(place / (2d * count)) is var turn
                => turn < count ? Showing(turn, pace) : Showing(double.BitDecrement(2d * count - turn), -pace),
            _ => Showing(place < 0d ? 0d : count - 1d, pace: 0d),
        };

        (int Index, double Since, double Pace) Showing(double at, double pace) => ((int)at, (at - double.Floor(at)) / held.Rate, pace);
    }

    [Description("Motion of the picture that shows toward the one before it, laid over a picture of any shape, and seconds of the clip that pass in a second. None where nothing shows or nothing can move")]
    internal Option<(Picture Vectors, shading_motion_field Field, float Pace)> Motion(EffectContext context, PictureSequence held)
        => held.Count == Some(1) ? None : At(context, held).Map(shown => {
            int other = shown.Index is 0 ? 1 : shown.Index - 1;
            return ((Picture)new Picture.Generated(held.Extent, new OpticalFlow(held.Picture(shown.Index), held.Picture(other), FlowSettings.Default)),
                ShadingTypes.shading_motion_field_displacement((float)((other - shown.Index) / held.Rate)) with { moment = -(float)shown.Since, fit = shading_picture_fit.covering }, (float)shown.Pace);
        });

    // --- [READING]

    [Description("What the movie states beside its pictures, its light levels among it, or what the first of numbered pictures does")]
    public IO<FileMetadata> Metadata() => Open(Path).Map(static held => held.Metadata);

    [GeneratedRegex(@"^(?<name>.*?)(?<number>\d+)$", RegexOptions.CultureInvariant)]
    private static partial Regex Numbering { get; }

    private static Seq<string> Movies => OperatingSystem.IsMacOSVersionAtLeast(26) ? AppleMovies.Extensions : [];

    [Description("Opens the clip in light of the sRGB primaries, unbounded. A picture of it is read once it is drawn")]
    internal static IO<PictureSequence> Open(string path)
        => OperatingSystem.IsMacOSVersionAtLeast(26) && Movies.Exists(extension => extension.Equals(System.IO.Path.GetExtension(path), StringComparison.OrdinalIgnoreCase))
            ? AppleMovies.Open(path)
            : from files in IO.lift(() => Numbered(path))
              from first in PictureFile.Open(files[0], static image => image.Pixels(new()).Map(pixels => (pixels.Extent, image.Metadata)))
              select Sequenced(first.Extent, PicturesPerSecond, files.Length, first.Metadata, index => files[index], index => PictureFile.Streamed(files[index], new()));

    internal static PictureSequence Sequenced(PixelExtent extent, double rate, int count, FileMetadata metadata, Func<int, string> file, Func<int, IO<PixelReader>> opened)
        => new(extent, rate, index => new Picture.Image(new PixelSource.Deferred(
            new XxHash128().Integer(new ImageLocation(file(index)).Digest(new())).Integer(index).GetCurrentHashAsUInt128(),
            new PixelContent.Colors(AlphaConvention.Associated, ColorEncoding.LinearSrgb),
            opened(index).Bind(pixels => IO.lift(Fault.Unless(pixels.Extent == extent, ImagingReason.Mismatch, (file(index), pixels.Extent, extent))
                .Map(_ => pixels.Converted(ColorEncoding.LinearSrgb))))))) { Count = count, Metadata = metadata };

    [Description("Files of one numbering from its first number to its last. A number left out shows the picture before it")]
    private static ImmutableArray<string> Numbered(string path) {
        return Numbering.Match(System.IO.Path.GetFileNameWithoutExtension(path)) is { Success: true } parts && System.IO.Path.GetDirectoryName(System.IO.Path.GetFullPath(path)) is { } folder
            ? Filled(toSeq(Directory.EnumerateFiles(folder, $"*{System.IO.Path.GetExtension(path)}")).Choose(file => Number(file, parts.Groups["name"].Value)).OrderBy(static row => row.Number).ToArray())
            : [path];

        static Option<(string File, int Number)> Number(string file, string name)
            => Numbering.Match(System.IO.Path.GetFileNameWithoutExtension(file)) is { Success: true } found && found.Groups["name"].Value == name
                && int.TryParse(found.Groups["number"].ValueSpan, NumberStyles.None, CultureInfo.InvariantCulture, out int number) ? Some((file, number)) : None;

        static ImmutableArray<string> Filled((string File, int Number)[] rows)
            => [.. rows.Zip(rows.Skip(1).Select(static next => next.Number).Append(rows[^1].Number + 1), static (row, next) => Enumerable.Repeat(row.File, next - row.Number)).SelectMany(identity)];
    }
}
