using System.Drawing;
using System.Text;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using TinyEXR;
using Wacton.Unicolour;

namespace Rasm.Imaging.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ExrHeader {
    private const string InteropId = "colorInteropID";
    private const string InteropData = "data";
    private const string CapDate = "capDate";
    private const string Software = "Software";
    private const string UtcOffset = "utcOffset";
    private const string XDensity = "xDensity";

    // --- [WRITING]

    internal static Header Describe(Seq<Channel> channels, ImageFile.Exr file, PixelStream shape, Option<string> partName, Option<ColorEncoding> encoding, bool colored,
        bool lossless, FileMetadata metadata, Seq<HeaderAttribute> attributes) {
        Header header = new(file.Tiles.IsSome ? PartType.Tiled : PartType.Scanline, Window(shape.Window, file.DisplayOrigin), channels,
            lossless && file.Compression == ExrCompression.Pxr24 ? TinyEXR.Compression.ZIP : file.Compression.Method,
            file.Tiles.Exists(static tiles => tiles.Levels) ? LineOrder.RandomY : LineOrder.IncreasingY,
            displayWindow: Window(new Rectangle(Point.Empty, new Size(shape.Extent.Width, shape.Extent.Height)), file.DisplayOrigin),
            tiles: file.Tiles.Map(static tiles => new TileDescription((uint)tiles.Edge, (uint)tiles.Edge, tiles.Levels ? TileLevelMode.MipmapLevels : TileLevelMode.OneLevel)).ValueUnsafe(),
            name: partName.ValueUnsafe(),
            chromaticities: encoding.Map(static held => held.Gamut.Configuration.Rgb).Map(static rgb => new Chromaticities(
                (float)rgb.ChromaticityR.X, (float)rgb.ChromaticityR.Y, (float)rgb.ChromaticityG.X, (float)rgb.ChromaticityG.Y,
                (float)rgb.ChromaticityB.X, (float)rgb.ChromaticityB.Y, (float)rgb.WhitePoint.Chromaticity.X, (float)rgb.WhitePoint.Chromaticity.Y)).ToNullable(),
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
        Option<string> stamp = Text(header, CapDate);
        Option<DateTimeOffset> created =
            from held in stamp
            from offset in header.TryGetFloatAttribute(UtcOffset, out float seconds) && float.Abs(seconds) <= TimeSpan.FromHours(14).TotalSeconds
                ? Some(TimeSpan.FromSeconds(-seconds)) : None
            from stamped in FileMetadata.Stamped(held, offset)
            select stamped;
        return FileMetadata.Of(Text(header, Software), Seq((stamp, (FileMetadata.Empty with { Created = created }).Zone)),
            header.TryGetFloatAttribute(XDensity, out float density) ? Some((double)density) : None,
            toSeq(header.Attributes.Where(static attribute => attribute.TypeName is "string" && attribute.Name is not (CapDate or Software or InteropId))
                .Select(static attribute => (attribute.Name, Encoding.UTF8.GetString(attribute.Data)))));
    }

    internal static PixelContent Content(Header header, Option<AlphaConvention> alpha)
        => alpha.Filter(_ => Text(header, InteropId) != InteropData).Match<PixelContent>(
            association => new PixelContent.Colors(association, GamutOf(header).Map(static gamut => new ColorEncoding(gamut, new Transfer.Linear()))),
            static () => new PixelContent.Values());

    private static Option<Gamut> GamutOf(Header header)
        => (header.TryGetIntAttribute("acesImageContainerFlag", out int aces) && aces is 1 ? Gamut.OfInterop("lin_ap0_scene") : Option<Gamut>.None)
            | Text(header, InteropId).Bind(Gamut.OfInterop)
            | Optional(header.Chromaticities).Match(
                Some: static stated => Gamut.Of(
                    new(stated.RedX, stated.RedY), new(stated.GreenX, stated.GreenY), new(stated.BlueX, stated.BlueY), new WhitePoint(stated.WhiteX, stated.WhiteY)).ToOption(),
                None: static () => Some(Gamut.StandardRgb));

    private static Option<string> Text(Header header, string name)
        => Optional(header.Attributes.FirstOrDefault(attribute => attribute.TypeName is "string" && string.Equals(attribute.Name, name, StringComparison.Ordinal)))
            .Map(static attribute => Encoding.UTF8.GetString(attribute.Data));
}
