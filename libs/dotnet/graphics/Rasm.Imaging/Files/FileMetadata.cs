using System.Buffers;
using System.ComponentModel;
using System.Globalization;
using BitMiracle.LibTiff.Classic;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Pixels;
using SixLabors.ImageSharp.Metadata.Profiles.Exif;

namespace Rasm.Imaging.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record FileMetadata(Option<string> Software, Option<DateTimeOffset> Created, Option<double> Density, Map<string, string> Fields) {
    private const string StampForm = "yyyy:MM:dd HH:mm:ss";
    private const string ZoneForm = "zzz";
    private const string FieldBreak = ": ";
    private static readonly SearchValues<char> s_descriptionDelimiters = SearchValues.Create("\0\r\n\f\u0085\u2028\u2029");

    public static FileMetadata Empty { get; } = new(None, None, None, Map<string, string>());

    [Description("Luminance of the brightest pixel, each by its brightest channel. A file of PQ or HLG states what its picture holds where this is left out")]
    public Option<UnitsNet.Luminance> Peak { get; init; }

    [Description("Mean luminance of the picture, each pixel by its brightest channel. A file of PQ or HLG states what its picture holds where this is left out")]
    public Option<UnitsNet.Luminance> Average { get; init; }

    [Description("Display the picture was graded on. DisplayDevice.From brings its signal to another display")]
    public Option<DisplayDevice> Mastered { get; init; }

    internal Option<ushort> FocalLengthIn35mmFilm { get; init; }

    public Option<string> Stamp => Created.Map(static created => created.ToString(StampForm, CultureInfo.InvariantCulture));
    public Option<string> Zone => Created.Map(static created => string.Create(CultureInfo.InvariantCulture, $"{created:zzz}"));
    public Fin<Option<string>> Description
        => Fields.IsEmpty
            ? Option<string>.None
            : Fields.ToSeq().Find(static row => row.Key.Length is 0 || row.Key.Contains(FieldBreak, StringComparison.Ordinal)
                    || row.Key.AsSpan().ContainsAny(s_descriptionDelimiters) || row.Value.AsSpan().ContainsAny(s_descriptionDelimiters))
                .Match<Fin<Option<string>>>(
                    Some: static row => Fault.Of(ImagingReason.Malformed, row.Key),
                    None: () => Some(string.Join('\n', Fields.ToSeq().Map(static row => row.Key + FieldBreak + row.Value))));

    internal ImageFacts Facts
        => (Software.IsSome ? ImageFacts.Software : ImageFacts.None) | (Created.IsSome ? ImageFacts.Created : ImageFacts.None)
            | (Density.IsSome ? ImageFacts.Density : ImageFacts.None) | (Fields.IsEmpty ? ImageFacts.None : ImageFacts.Fields)
            | (Peak.IsSome || Average.IsSome ? ImageFacts.LightLevels : ImageFacts.None) | (Mastered.IsSome ? ImageFacts.Mastering : ImageFacts.None);

    internal FileMetadata Levelled(UnitsNet.Luminance peak, UnitsNet.Luminance average) => this with { Peak = Peak | Some(peak), Average = Average | Some(average) };

    // --- [READING]

    [Description("Focal length in pixels from the 35 mm equivalent in EXIF. Use the full frame, which may be rotated or scaled uniformly. Cropping changes the ratio to its longer side")]
    public Option<float> FocalLength(PixelExtent picture)
        => FocalLengthIn35mmFilm.Filter(static length => length > 0).Map(length => length / 36f * int.Max(picture.Width, picture.Height));

    internal static FileMetadata Of(Option<string> software, Seq<(Option<string> Stamp, Option<TimeSpan> Offset)> captured, Option<double> density, Seq<(string Key, string Value)> fields) {
        Option<DateTimeOffset> created = captured.Choose(static row => row.Stamp.Bind(stamp => row.Offset.Bind(offset => Stamped(stamp, offset)))).Head;
        Seq<(string Key, string Value)> unzoned = created.IsSome ? [] : captured.Choose(static row => row.Stamp).Take(1).Map(static stamp => (nameof(ExifTag.DateTimeOriginal), stamp));
        return new(software, created, density.Filter(static dots => dots is > 0d and < double.PositiveInfinity), Map<string, string>().AddOrUpdateRange(unzoned + fields));
    }

    public static Option<DateTimeOffset> Stamped(string stamp, TimeSpan offset)
        => Local(stamp).Filter(local => offset.Ticks % TimeSpan.TicksPerMinute is 0 && offset.TotalHours is >= -14d and <= 14d
                && local.Ticks - offset.Ticks >= DateTime.MinValue.Ticks && local.Ticks - offset.Ticks <= DateTime.MaxValue.Ticks)
            .Map(local => new DateTimeOffset(local, offset));

    public static Option<TimeSpan> Zoned(string zone)
        => DateTimeOffset.TryParseExact(zone, ZoneForm, CultureInfo.InvariantCulture, DateTimeStyles.None, out DateTimeOffset held) ? Some(held.Offset) : None;

    public static Seq<(string Key, string Value)> Fielded(string description)
        => toSeq(description.ReplaceLineEndings("\n").Split('\n', StringSplitOptions.RemoveEmptyEntries))
            .Choose(static line => line.Split(FieldBreak, 2) is [{ Length: > 0 } key, var value] ? Some((Key: key, Value: value)) : None);

    internal static Option<DateTime> Local(string stamp)
        => DateTime.TryParseExact(stamp, StampForm, CultureInfo.InvariantCulture, DateTimeStyles.None, out DateTime local) ? Some(local) : None;

    internal static Option<double> DotsPerInch(double resolution, int unit)
        => unit switch {
            (int)ResUnit.INCH => resolution,
            (int)ResUnit.CENTIMETER => resolution * 2.54d,
            _ => None,
        };
}
