using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Text;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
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

public sealed record ExrLayer<TPixels>(Option<string> Name, TPixels Pixels, ExrChannels Channels) where TPixels : notnull {
    public Option<OutputDepth> Depth { get; init; }

    public ExrLayer<TNext> Map<TNext>(Func<TPixels, TNext> map) where TNext : notnull => new(Name, map(Pixels), Channels) { Depth = Depth };
}

public sealed record ExrTiles(int Width, int Height, bool Levels = false) {
    public TileRoundingMode Rounding { get; init; }

    public ExrTiles(int edge = 64, bool levels = false) : this(edge, edge, levels) { }
}

public sealed record ExrPlane(int Part, Option<string> PartName, Option<string> Layer, Seq<string> Channels, bool Deep, PixelContent Content) {
    public Option<PixelExtent> DisplayExtent { get; init; }
    public int Levels { get; init; } = 1;
    internal Option<(Box2i Data, Box2i Display, TinyEXR.Compression Compression, Seq<(PixelType Type, int X, int Y, bool Linear)> Samples)> Generation { get; init; }

    public Option<string> Name => Layer | PartName;
    public Seq<string> Components => Channels.Map(Component);
    public Option<Box2i> DataWindow => Generation.Map(static held => held.Data);
    public Option<Box2i> DisplayWindow => Generation.Map(static held => held.Display);
    public Option<string> DefaultSample => Channels is [var single] && Component(single) is not "Y" ? Some(single) : None;

    internal static string Component(string name) => LocalName(name).ToUpperInvariant();

    internal static string LocalName(string name) => name[(name.LastIndexOf('.') + 1)..];
    internal static Option<string> Prefix(string name) => name.LastIndexOf('.') is > 0 and var dot ? Some(name[..dot]) : None;
}

[SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class ExrCompression {
    public static readonly ExrCompression Uncompressed = new("none", TinyEXR.Compression.None);
    public static readonly ExrCompression Rle = new("rle", TinyEXR.Compression.RLE);
    public static readonly ExrCompression Zips = new("zips", TinyEXR.Compression.ZIPS);
    public static readonly ExrCompression Zip = new("zip", TinyEXR.Compression.ZIP);
    public static readonly ExrCompression Piz = new("piz", TinyEXR.Compression.PIZ);
    public static readonly ExrCompression Pxr24 = new("pxr24", TinyEXR.Compression.PXR24);
    public static readonly ExrCompression B44 = new("b44", TinyEXR.Compression.B44);
    public static readonly ExrCompression B44A = new("b44a", TinyEXR.Compression.B44A);
    public static readonly ExrCompression Htj2k256 = new("htj2k256", TinyEXR.Compression.HTJ2K256);
    public static readonly ExrCompression Htj2k32 = new("htj2k32", TinyEXR.Compression.HTJ2K32);

    internal TinyEXR.Compression Method { get; }
}

internal sealed record ExrLayout(Seq<Option<Channel>> Samples, Option<AlphaConvention> Alpha, bool LuminanceChroma = false) {
    private static readonly FrozenDictionary<string, (int Family, int Component)> s_roles = new (string Name, int Family, int Component)[] {
        ("R", 0, 0), ("Red", 0, 0), ("G", 0, 1), ("Green", 0, 1), ("B", 0, 2), ("Blue", 0, 2), ("A", 0, 3), ("Alpha", 0, 3),
        ("X", 1, 0), ("Y", 1, 1), ("Z", 1, 2), ("Depth", 1, 2), ("W", 1, 3),
        ("U", 2, 0), ("V", 2, 1), (ExrChannels.Opacity, 3, 3),
    }.ToFrozenDictionary(static row => row.Name, static row => (row.Family, row.Component), StringComparer.OrdinalIgnoreCase);

    private static readonly Seq<string> s_chroma = ["Y", "RY", "BY"];

    internal Option<Channel> Integers
        => Alpha.IsNone && !LuminanceChroma
            ? Samples[0].Filter(source => source.PixelType is PixelType.UInt && Samples.Somes().ForAll(held => ReferenceEquals(held, source))) : None;

    internal static Option<ExrLayout> Of(Seq<Channel> channels) {
        Option<Channel> Named(string name) => channels.Find(channel => string.Equals(ExrPlane.LocalName(channel.Name), name, StringComparison.Ordinal));
        return s_chroma.ForAll(name => Named(name).IsSome) && Seq("R", "G", "B").ForAll(name => Named(name).IsNone)
            ? new ExrLayout(s_chroma.Add("A").Map(Named).Strict(), Named("A").IsSome ? AlphaConvention.Associated : AlphaConvention.Opaque, LuminanceChroma: true)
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
           select new ExrLayout(Seq(0, 1, 2, 3).Map(component => picked.At(component)).Strict(),
               layout.Names.Count is 4 ? layout.Alpha : layout.Alpha.Map(static _ => AlphaConvention.Opaque));

    internal static ExrLayout Scalar(Channel channel) => new([Some(channel), Some(channel), Some(channel), None], None);

    private static ExrLayout Placed(Seq<(int Family, int Component, Channel Channel)> filled, int family) {
        Seq<(int Family, int Component, Channel Channel)> primary = filled.Filter(row => row.Family == family && row.Component < 3).Strict();
        Option<Channel> lone = primary is [var one] ? Some(one.Channel) : None;
        bool color = family is 0 || lone.Exists(static channel => ExrPlane.Component(channel.Name) is "Y");
        Option<(int Family, int Component, Channel Channel)> alpha = filled.Find(row => row.Component is 3 && row.Family == family)
            | filled.Find(row => color && row.Component is 3 && row.Family is 0 or 3);
        return new ExrLayout(
            Seq(0, 1, 2, 3).Map(component => component is 3 ? alpha.Map(static row => row.Channel)
                : primary.Find(row => row.Component == component).Map(static row => row.Channel) | lone).Strict(),
            color && !primary.IsEmpty ? Some(alpha.Match(static row => row.Family is 3 ? AlphaConvention.Straight : AlphaConvention.Associated,
                static () => AlphaConvention.Opaque)) : None);
    }
}

public sealed class ChannelNaming(string beautyLayer, Func<PlaneRole, string> guideName, string positionLayer, string inverseDepthLayer, Matrix4x4 fromZUp, Matrix4x4 viewAxes) {
    public Func<PlaneRole, string> MatteLayer { get; init; } = static role => role.ToString();

    public ExrLayer<TPixels> Beauty<TPixels>(TPixels beauty, bool alpha) where TPixels : notnull => new(beautyLayer, beauty, alpha ? ExrChannels.Rgba : ExrChannels.Rgb);

    public static ExrChannels Layout(PlaneRole role)
        => role.IsColor ? ExrChannels.Rgb
            : role == PlaneRole.Depth || role == PlaneRole.InverseDepth ? ExrChannels.Z
            : role == PlaneRole.Normal || role == PlaneRole.Position ? ExrChannels.Xyz
            : ExrChannels.V;

    public ExrLayer<Picture> Guide(PlaneRole role, Picture plane, Option<Camera> view = default)
        => new(guideName(role), role == PlaneRole.Normal
            ? new Picture.Transformed(plane, new ColorTransform.Affine(view.Map(camera => Matrix4x4.CreateFromQuaternion(Quaternion.Conjugate(camera.Orientation)) * viewAxes).IfNone(fromZUp)))
            : plane, Layout(role));

    public ExrLayer<Picture> Position(Picture distance, Camera camera)
        => new(positionLayer, new Picture.Positional(distance, new PositionalOperation.WorldPosition(camera, fromZUp)), ExrChannels.Xyz);

    public ExrLayer<Picture> InverseDepth(Picture distance)
        => new(inverseDepthLayer, new Picture.Positional(distance, new PositionalOperation.Reciprocal()), ExrChannels.Z);

    public Seq<ExrLayer<Map<ushort, Vector3>>> Mattes(PlaneRole role, Seq<(ushort Id, Option<string> Name, Vector3 Color)> identities) {
        return identities.IsEmpty ? [] : Named(MatteLayer(role));

        Seq<ExrLayer<Map<ushort, Vector3>>> Named(string layer)
            => (Name: layer, Colors: toMap(identities.Map(static owner => (owner.Id, owner.Color))))
                .Cons(toSeq(identities.GroupBy(static owner => owner.Name.IfNone(() => owner.Id.ToString(CultureInfo.InvariantCulture)), StringComparer.Ordinal))
                    .Map(group => (Name: $"{layer}.{group.Key}", Colors: toMap(group.Select(static owner => (owner.Id, owner.Color))))))
                .Map(static matte => new ExrLayer<Map<ushort, Vector3>>(matte.Name, matte.Colors, ExrChannels.Rgba));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ExrHeader {
    private const string InteropId = "colorInteropID";
    private const string InteropData = "data";
    private const string CapDate = "capDate";
    private const string Software = "Software";
    private const string UtcOffset = "utcOffset";
    private const string XDensity = "xDensity";

    extension(Channel channel) {
        internal int RowBytes(long width) => (int)width / channel.XSampling * (channel.PixelType is PixelType.Half ? sizeof(ushort) : sizeof(float));
    }

    extension(BlockInfo block) {
        internal int Level => int.Min(block.LevelX, block.LevelY);
    }

    extension(Header header) {
        internal long Reduced(long size, int level)
            => long.Max(1L, (header.Tiles is { RoundingMode: TileRoundingMode.RoundUp } ? size + (1L << level) - 1L : size) >> level);
    }

    // --- [WRITING]

    internal static Header Describe(Seq<Channel> channels, PictureFile.Exr file, PixelReader shape, Option<string> partName, Option<ColorEncoding> encoding, bool colored,
        TinyEXR.Compression compression, FileMetadata metadata, Seq<HeaderAttribute> attributes) {
        Header header = new(file.Tiles.IsSome ? PartType.Tiled : PartType.Scanline, Window(shape.Window, file.DisplayOrigin), channels, compression,
            file.Tiles.Exists(static tiles => tiles.Levels) ? LineOrder.RandomY : LineOrder.IncreasingY,
            displayWindow: Window(new Rectangle(Point.Empty, new Size(shape.Extent.Width, shape.Extent.Height)), file.DisplayOrigin),
            tiles: file.Tiles.Map(static tiles => new TileDescription((uint)tiles.Width, (uint)tiles.Height, tiles.Levels ? TileLevelMode.MipmapLevels : TileLevelMode.OneLevel, tiles.Rounding)).ValueUnsafe(),
            name: partName.ValueUnsafe(),
            chromaticities: encoding.Map(static held => held.Gamut.Coordinates.Map(static at => (float)at).Strict())
                .Map(static at => new Chromaticities(at[0], at[1], at[2], at[3], at[4], at[5], at[6], at[7])).ToNullable(),
            attributes: [
                .. metadata.Stamp.Map(static stamp => Attribute(CapDate, stamp)).ToSeq(),
                .. metadata.Software.Map(static software => Attribute(Software, software)).ToSeq(),
                .. (colored ? encoding.Bind(static held => held.Gamut.InteropId) : Some(InteropData)).Map(static id => Attribute(InteropId, id)).ToSeq(),
                .. metadata.Fields.ToSeq().Map(static field => field.Key is CapDate or Software or InteropId or UtcOffset or XDensity
                    ? throw new NotSupportedException(field.Key) : Attribute(field.Key, field.Value)),
                .. attributes,
            ]);
        metadata.Fields.ToSeq().Iter(field => ignore(header.WithIntAttribute(field.Key, default)));
        return (metadata.Created.Map(static created => (Name: UtcOffset, Value: (float)-created.Offset.TotalSeconds)).ToSeq()
                + metadata.Density.Map(static density => (Name: XDensity, Value: (float)density)).ToSeq())
            .Fold(header, static (held, attribute) => held.WithFloatAttribute(attribute.Name, attribute.Value));
    }

    private static HeaderAttribute Attribute(string name, string value) => new(name, "string", Encoding.UTF8.GetBytes(value));

    private static Box2i Window(Rectangle window, Point displayOrigin)
        => new(checked(window.X + displayOrigin.X), checked(window.Y + displayOrigin.Y),
            int.CreateChecked((long)window.X + displayOrigin.X + window.Width - 1), int.CreateChecked((long)window.Y + displayOrigin.Y + window.Height - 1));

    // --- [READING]

    internal static FileMetadata Metadata(Header header) {
        Option<TimeSpan> offset = header.TryGetFloatAttribute(UtcOffset, out float seconds) && float.Abs(seconds) <= TimeSpan.FromHours(14).TotalSeconds
            ? Some(TimeSpan.FromSeconds(-seconds)) : None;
        return FileMetadata.Of(Text(header, Software), Seq((Text(header, CapDate), offset)),
            header.TryGetFloatAttribute(XDensity, out float density) ? Some((double)density) : None,
            toSeq(header.Attributes.Where(static attribute => attribute.TypeName is "string" && attribute.Name is not (CapDate or Software or InteropId))
                .Select(static attribute => (attribute.Name, Encoding.UTF8.GetString(attribute.Data)))));
    }

    internal static PixelContent Content(Header header, Option<AlphaConvention> alpha)
        => alpha.Filter(_ => Text(header, InteropId) != InteropData).Match<PixelContent>(
            association => new PixelContent.Colors(association, GamutOf(header).Map(ColorEncoding.Linear)),
            static () => new PixelContent.Values());

    private static Option<Gamut> GamutOf(Header header)
        => (header.TryGetIntAttribute("acesImageContainerFlag", out int aces) && aces is 1 ? Gamut.OfInterop("lin_ap0_scene") : Option<Gamut>.None)
            | Text(header, InteropId).Bind(Gamut.OfInterop)
            | Optional(header.Chromaticities).Match(
                Some: static stated => Gamut.Of([stated.RedX, stated.RedY, stated.GreenX, stated.GreenY, stated.BlueX, stated.BlueY, stated.WhiteX, stated.WhiteY]).ToOption(),
                None: static () => Some(Gamut.StandardRgb));

    private static Option<string> Text(Header header, string name)
        => Optional(header.Attributes.FirstOrDefault(attribute => attribute.TypeName is "string" && string.Equals(attribute.Name, name, StringComparison.Ordinal)))
            .Map(static attribute => Encoding.UTF8.GetString(attribute.Data));
}
