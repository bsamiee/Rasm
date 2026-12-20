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

    internal static Header Describe(
        Seq<Channel> channels, Compression compression, Box2i data, Box2i display, Option<string> partName,
        Option<ColorEncoding> encoding, bool colored, FileMetadata metadata) {
        Option<Chromaticities> gamut = encoding.Map(static held => held.Gamut.Configuration.Rgb).Map(static rgb => new Chromaticities(
            (float)rgb.ChromaticityR.X, (float)rgb.ChromaticityR.Y, (float)rgb.ChromaticityG.X, (float)rgb.ChromaticityG.Y,
            (float)rgb.ChromaticityB.X, (float)rgb.ChromaticityB.Y, (float)rgb.WhitePoint.Chromaticity.X, (float)rgb.WhitePoint.Chromaticity.Y));
        Header header = new(PartType.Scanline, data, channels, compression, displayWindow: display,
            name: partName.ValueUnsafe(), chromaticities: gamut.ToNullable());
        Seq<HeaderAttribute> attributes = [
            .. metadata.Stamp.Map(static stamp => Attribute(CapDate, stamp)).ToSeq(),
            .. metadata.Software.Map(static software => Attribute(Software, software)).ToSeq(),
            .. (colored ? encoding.Bind(static held => held.Gamut.InteropId) : Some(InteropData)).Map(static id => Attribute(InteropId, id)).ToSeq(),
            .. metadata.Fields.ToSeq().Map(field => {
                _ = header.WithIntAttribute(field.Key, default);
                return field.Key is CapDate or Software or InteropId or UtcOffset or XDensity
                    ? throw new ArgumentException(field.Key, nameof(metadata)) : Attribute(field.Key, field.Value);
            }),
        ];
        Header described = new(PartType.Scanline, data, channels, compression, displayWindow: display,
            name: header.Name, chromaticities: header.Chromaticities, attributes: attributes);
        return (metadata.Created.Map(static created => (Name: UtcOffset, Value: (float)-created.Offset.TotalSeconds)).ToSeq()
                + metadata.Density.Map(static density => (Name: XDensity, Value: (float)density)).ToSeq())
            .Fold(described, static (held, attribute) => held.WithFloatAttribute(attribute.Name, attribute.Value));
    }

    internal static FileMetadata Metadata(Header header)
        => new(Text(header, Software),
            from stamp in Text(header, CapDate)
            from offset in header.TryGetFloatAttribute(UtcOffset, out float seconds) && float.Abs(seconds) <= TimeSpan.FromHours(14).TotalSeconds
                ? Some(TimeSpan.FromSeconds(-seconds)) : None
            from created in FileMetadata.Stamped(stamp, offset)
            select created,
            header.TryGetFloatAttribute(XDensity, out float density) ? Some((double)density) : None,
            toMap(header.Attributes.Where(static attribute => attribute.TypeName is "string" && attribute.Name is not (CapDate or Software or InteropId))
                .Select(static attribute => (attribute.Name, Encoding.UTF8.GetString(attribute.Data)))));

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

    private static HeaderAttribute Attribute(string name, string value) => new(name, "string", Encoding.UTF8.GetBytes(value));

    internal static Fin<PixelExtent> Extent(Box2i window) => PixelExtent.Validated(int.CreateSaturating(window.Width), int.CreateSaturating(window.Height));

    internal static Box2i Window(Point origin, PixelExtent size, Point displayOrigin)
        => new(checked(origin.X + displayOrigin.X), checked(origin.Y + displayOrigin.Y),
            int.CreateChecked((long)origin.X + displayOrigin.X + size.Width - 1), int.CreateChecked((long)origin.Y + displayOrigin.Y + size.Height - 1));
}
