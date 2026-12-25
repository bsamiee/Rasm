using System.Globalization;
using Rasm.Imaging.Pixels;
using TinyEXR;

namespace Rasm.Imaging.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ExrChannels(Seq<string> Names, Option<AlphaConvention> Alpha = default) {
    internal const string Opacity = "opacity";

    public static ExrChannels Rgb { get; } = new(["R", "G", "B"], AlphaConvention.Associated);
    public static ExrChannels Rgba { get; } = new(["R", "G", "B", "A"], AlphaConvention.Associated);
    public static ExrChannels RgbOpacity { get; } = new(["R", "G", "B", Opacity], AlphaConvention.Straight);
    public static ExrChannels Z { get; } = new(["Z"]);
    public static ExrChannels Xyz { get; } = new(["X", "Y", "Z"]);
    public static ExrChannels Xyzw { get; } = new(["X", "Y", "Z", "W"]);
    public static ExrChannels V { get; } = new(["V"]);
}

public sealed record ExrLayer<TPixels>(Option<string> Name, TPixels Pixels, ExrChannels Channels) where TPixels : notnull;

public sealed record ExrPlane(int Part, Option<string> PartName, Option<string> Layer, Seq<string> Channels, bool Deep, PixelContent Content) {
    public Option<PixelExtent> DisplayExtent { get; init; }
    internal Option<(FileGeneration File, Box2i Data, Box2i Display, Compression Compression, Seq<(PixelType Type, int X, int Y, bool Linear)> Samples)> Generation { get; init; }

    public Option<string> Name => Layer | PartName;
    public Seq<string> Components => Channels.Map(Component);
    public Option<Box2i> DataWindow => Generation.Map(static held => held.Data);
    public Option<Box2i> DisplayWindow => Generation.Map(static held => held.Display);
    public Option<string> DefaultSample => Channels is [var single] && Component(single) is not "Y" ? Some(single) : None;

    internal static string Component(string name) => LocalName(name).ToUpperInvariant();

    internal static string LocalName(string name) => name[(name.LastIndexOf('.') + 1)..];
}

[SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class ExrCompression {
    public static readonly ExrCompression Uncompressed = new("none", Compression.None);
    public static readonly ExrCompression Rle = new("rle", Compression.RLE);
    public static readonly ExrCompression Zips = new("zips", Compression.ZIPS);
    public static readonly ExrCompression Zip = new("zip", Compression.ZIP);
    public static readonly ExrCompression Piz = new("piz", Compression.PIZ);
    public static readonly ExrCompression Pxr24 = new("pxr24", Compression.PXR24);
    public static readonly ExrCompression B44 = new("b44", Compression.B44);
    public static readonly ExrCompression B44A = new("b44a", Compression.B44A);
    public static readonly ExrCompression Htj2k256 = new("htj2k256", Compression.HTJ2K256);
    public static readonly ExrCompression Htj2k32 = new("htj2k32", Compression.HTJ2K32);

    internal Compression Method { get; }
}

internal sealed record ExrLayout(Seq<(string Name, Channel? Source)> Samples, Option<AlphaConvention> Alpha, bool LuminanceChroma = false) {
    private static readonly FrozenDictionary<string, (int Family, int Component)> s_roles = new (string Name, int Family, int Component)[] {
        ("R", 0, 0), ("Red", 0, 0), ("G", 0, 1), ("Green", 0, 1), ("B", 0, 2), ("Blue", 0, 2), ("A", 0, 3), ("Alpha", 0, 3),
        ("X", 1, 0), ("Y", 1, 1), ("Z", 1, 2), ("Depth", 1, 2), ("W", 1, 3),
        ("U", 2, 0), ("V", 2, 1), (ExrChannels.Opacity, 3, 3),
    }.ToFrozenDictionary(static row => row.Name, static row => (row.Family, row.Component), StringComparer.OrdinalIgnoreCase);

    internal bool Subsampled => Samples.Exists(static held => held.Source is { } channel && channel is not { XSampling: 1, YSampling: 1 });

    internal Option<Channel> ExactUInt32
        => Alpha.IsNone && !LuminanceChroma && Samples[0].Source is { PixelType: PixelType.UInt } source && Samples.ForAll(held => held.Source is null || held.Source == source)
            ? Some(source) : None;

    internal static Option<ExrLayout> Of(Seq<Channel> channels) {
        FrozenSet<string> names = channels.Map(static channel => ExrPlane.LocalName(channel.Name)).ToFrozenSet(StringComparer.Ordinal);
        return names.IsSupersetOf(["Y", "RY", "BY"]) && !names.Overlaps(["R", "G", "B"])
            ? new ExrLayout(channels.Map(static channel => (Name: ExrPlane.LocalName(channel.Name), Source: (Channel?)channel))
                .Filter(static held => held.Name is "Y" or "RY" or "BY" or "A"), names.Contains("A") ? AlphaConvention.Associated : AlphaConvention.Opaque, LuminanceChroma: true)
            : toSeq(channels.Choose(static channel => s_roles.TryGetValue(ExrPlane.LocalName(channel.Name), out (int Family, int Component) role)
                    ? Some((role.Family, role.Component, Channel: channel)) : None)
                .OrderBy(static row => row.Family)) switch {
                    [] => None,
                    var filled => Placed(filled, filled.Find(static row => row.Component < 3).Map(static row => row.Family).IfNone(filled[0].Family)),
                };
    }

    internal static Fin<ExrLayout> Exact(ExrChannels layout, Seq<Channel> channels)
        => from sized in Fault.Unless(layout.Names.Count is >= 1 and <= 4, ImagingReason.Range, layout.Names)
           from picked in layout.Names.Traverse(name => channels.Find(channel => string.Equals(channel.Name, name, StringComparison.Ordinal)
                   || string.Equals(ExrPlane.LocalName(channel.Name), name, StringComparison.Ordinal))
               .ToFin(Fault.Of(ImagingReason.NoSamples, name))).As()
           select Ordered(picked.Map(static Channel? (channel) => channel),
               layout.Names.Count is 4 ? layout.Alpha : layout.Alpha.Map(static _ => AlphaConvention.Opaque));

    private static ExrLayout Placed(Seq<(int Family, int Component, Channel Channel)> filled, int family) {
        Seq<(int Family, int Component, Channel Channel)> primary = filled.Filter(row => row.Family == family && row.Component < 3).Strict();
        Option<Channel> lone = primary is [var one] ? Some(one.Channel) : None;
        bool color = family is 0 || lone.Exists(static channel => ExrPlane.Component(channel.Name) is "Y");
        Option<(int Family, int Component, Channel Channel)> alpha = filled.Find(row => row.Component is 3 && row.Family == family)
            | filled.Find(row => color && row.Component is 3 && row.Family is 0 or 3);
        return Ordered(
            Seq(0, 1, 2, 3).Map(component => (component is 3 ? alpha.Map(static row => row.Channel)
                : primary.Find(row => row.Component == component).Map(static row => row.Channel) | lone).ValueUnsafe()),
            color && !primary.IsEmpty ? Some(alpha.Match(static row => row.Family is 3 ? AlphaConvention.Straight : AlphaConvention.Associated,
                static () => AlphaConvention.Opaque)) : None);
    }

    internal static ExrLayout Scalar(Channel channel) => Ordered([channel, channel, channel], None);

    private static ExrLayout Ordered(Seq<Channel?> channels, Option<AlphaConvention> alpha)
        => new(Seq(0, 1, 2, 3).Map(component => (component.ToString(CultureInfo.InvariantCulture), channels.ElementAtOrDefault(component))).Strict(), alpha);
}
