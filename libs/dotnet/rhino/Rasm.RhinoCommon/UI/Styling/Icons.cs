using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Drawing.Imaging;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text;
using Eto.Forms;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Presentation.Media;
using Rhino.Resources;
using Rhino.Runtime;
using Rhino.UI;
using SkiaSharp;

namespace Rasm.RhinoCommon.UI.Styling;

// --- [MODELS] --------------------------------------------------------------------------

public closed record IconResource {
    public const string Mark = "mark";

    internal static IconResource Presets { get; } = new Embedded(typeof(IconResource).Assembly, "presets.svg");

    internal static IconResource Options { get; } = new Embedded(typeof(IconResource).Assembly, "options.svg");

    public static Option<IconResource> PlugIn(Assembly plugIn) {
        string bare = $"{Mark}.svg";
        string nested = $"icons/{Mark}.svg";
        return Optional(plugIn.GetManifestResourceInfo(bare)).Map<IconResource>(_ => new Embedded(plugIn, bare))
            || Optional(plugIn.GetManifestResourceInfo(nested)).Map<IconResource>(_ => new Embedded(plugIn, nested));
    }

    public Fin<Icon> Drawn
        => this switch {
            Embedded { Assembly: var assembly, Id: var id } => Icon.Embedded(assembly, Icons.Stem(id)),
            Host { Id: var id } => Optional(ImageResources.SvgFromResourceId(id, darkMode: false)).ToFin(Fault.Of(RhinoReason.Missing, this))
                .Map<Icon>(light => new Icon.Art(id.ToString("D"), Encoded(light)) {
                    Dark = Optional(ImageResources.SvgFromResourceId(id, darkMode: true)).Filter(svg => !string.Equals(light, svg, StringComparison.Ordinal)).Map(Encoded),
                }),
        };

    private static SKData Encoded(string svg) => SKData.CreateCopy(Encoding.UTF8.GetBytes(svg));

    public sealed record Embedded(Assembly Assembly, string Id) : IconResource;

    public sealed record Host(Guid Id) : IconResource;
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class IconSlot {
    public static readonly IconSlot PanelTab = new(IO.lift(static () => Panels.IconSize.Width), Some(IO.lift(static () => Panels.ScaledIconSize)));
    public static readonly IconSlot PanelButton = new(Appearance.PanelButtonSize.Read, None);
    public static readonly IconSlot Small = new(IO.pure(16), None);
    public static readonly IconSlot DropDownItem = new(IO.lift(static () => HostUtils.RunningOnWindows switch { true => 16, false => 14 }), None);
    public static readonly IconSlot Banner = new(IO.pure(44), None);
    public static readonly IconSlot RenderTab = new(IO.lift(static () => HostUtils.RunningOnWindows switch { true => 16, false => 20 }), None);
    public static readonly IconSlot Page = new(IO.pure(128), None);
    public static readonly IconSlot Splash = new(IO.pure(128), None);
    public static readonly IconSlot ApplicationIcon = new(IO.pure(256), None);

    public IO<int> Extent { get; }

    private Option<IO<System.Drawing.Size>> Native { get; }

    internal IO<System.Drawing.Size> Square => Extent.Map(static extent => new System.Drawing.Size(extent, extent));

    internal IO<System.Drawing.Size> Device(Option<Control> owner)
        => Native.Filter(_ => owner.IsNone && Application.Instance is not null).IfNone(() =>
            from extent in Extent
            from scale in RhinoAppearance.Scale(owner)
            let side = (int)MathF.Ceiling(extent * scale)
            select new System.Drawing.Size(side, side));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Icons {
    private const int MaxIconSide = 256;
    private const int IcoHeaderSize = 22;
    private static readonly ConditionalWeakTable<Assembly, ConcurrentDictionary<(Type Image, string Id, bool Dark, int Width, int Height), Lazy<Fin<object>>>> s_caches = [];
    private static readonly Seq<float> s_scales = [1f, 2f];

    // --- [CACHE]

    public static IO<Unit> ClearCache => IO.lift(s_caches.Clear);

    // --- [ETO]

    public static IO<Eto.Drawing.Icon> Frames(IconResource icon, IconSlot slot)
        => slot.Extent.Bind(extent => Rendered(icon, new(extent, extent), new Eto.Drawing.Size(extent, extent), static assets => assets.Eto.Icons,
            svg => Frames(icon, svg, extent)));

    private static Fin<Eto.Drawing.Icon> Frames(IconResource icon, (string Svg, bool AdjustForDarkMode) svg, int extent)
        => s_scales.Traverse<Fin, Eto.Drawing.IconFrame>(scale => Frame(icon, svg, (int)MathF.Ceiling(extent * scale), scale)).As()
            .Bind(frames => Try.lift(() => new Eto.Drawing.Icon([.. frames])).Run().MapFail(error => Fault.Of(RhinoReason.Failed, icon, inner: error)));

    private static Fin<Eto.Drawing.IconFrame> Frame(IconResource icon, (string Svg, bool AdjustForDarkMode) svg, int side, float scale)
        => Png(svg, side, side, (side, side)).Bind(png => Try.lift(() => new Eto.Drawing.IconFrame(scale, new Eto.Drawing.Bitmap(png))).Run()
            .MapFail(error => Fault.Of(RhinoReason.Failed, icon, inner: error)));

    public static IO<Unit> Themed(IconResource icon, IconSlot slot, Option<Control> owner, Action<Eto.Drawing.Icon> write)
        => RhinoAppearance.Applied(owner, Frames(icon, slot).Bind(frames => IO.lift(() => write(frames))));

    // --- [DRAWING]

    public static IO<System.Drawing.Bitmap> Raster(IconResource icon, IconSlot slot, Option<Control> owner) => slot.Device(owner).Bind(pixels => Raster(icon, pixels));

    internal static IO<System.Drawing.Bitmap> Raster(IconResource icon, System.Drawing.Size pixels)
        => Rendered(icon, pixels, pixels, static assets => assets.SystemDrawing.Bitmaps, svg =>
            Optional(DrawingUtilities.BitmapFromSvg(svg.Svg, pixels.Width, pixels.Height, svg.AdjustForDarkMode)).ToFin(Fault.Of(RhinoReason.Missing, icon)));

    public static IO<System.Drawing.Icon> DrawingIcon(IconResource icon, IconSlot slot) => slot.Device(None).Bind(pixels => DrawingIcon(icon, pixels));

    internal static IO<System.Drawing.Icon> DrawingIcon(IconResource icon, System.Drawing.Size pixels)
        => Rendered(icon, pixels, pixels, static assets => assets.SystemDrawing.Icons, svg =>
            DrawingIcon(icon, svg, int.Min(pixels.Width, MaxIconSide), int.Min(pixels.Height, MaxIconSide)));

    private static Fin<System.Drawing.Icon> DrawingIcon(IconResource icon, (string Svg, bool AdjustForDarkMode) svg, int width, int height)
        => Png(svg, width, height, icon).Bind(png => Try.lift(() => Ico(png, width, height)).Run()
            .MapFail(error => Fault.Of(RhinoReason.Failed, icon, inner: error)));

    private static System.Drawing.Icon Ico(byte[] png, int width, int height) {
        byte[] buffer = new byte[IcoHeaderSize + png.Length];
        Span<byte> header = buffer.AsSpan(0, IcoHeaderSize);
        BinaryPrimitives.WriteUInt16LittleEndian(header[2..4], 1);
        BinaryPrimitives.WriteUInt16LittleEndian(header[4..6], 1);
        header[6] = width >= MaxIconSide ? (byte)0 : (byte)width;
        header[7] = height >= MaxIconSide ? (byte)0 : (byte)height;
        BinaryPrimitives.WriteUInt16LittleEndian(header[10..12], 1);
        BinaryPrimitives.WriteUInt16LittleEndian(header[12..14], 32);
        BinaryPrimitives.WriteInt32LittleEndian(header[14..18], png.Length);
        BinaryPrimitives.WriteInt32LittleEndian(header[18..22], IcoHeaderSize);
        png.CopyTo(buffer, IcoHeaderSize);
        using MemoryStream stream = new(buffer, writable: false);
        return new System.Drawing.Icon(stream);
    }

    // --- [PIXELS]

    internal static IO<SKImage> Pixels(System.Drawing.Bitmap bitmap)
        => (from rows in use(IO.lift(() => bitmap.LockBits(new System.Drawing.Rectangle(System.Drawing.Point.Empty, bitmap.Size), ImageLockMode.ReadOnly,
                    PixelFormat.Format32bppPArgb)), rows => IO.lift(() => bitmap.UnlockBits(rows)))
            let info = new SKImageInfo(bitmap.Width, bitmap.Height, SKColorType.Bgra8888, SKAlphaType.Premul)
            from image in IO.lift(() => Optional(SKImage.FromPixelCopy(info, rows.Scan0, rows.Stride)).ToFin(Fault.Of(RhinoReason.Missing, bitmap.Size)))
            select image).Bracket();

    private static Fin<byte[]> Png((string Svg, bool AdjustForDarkMode) svg, int width, int height, object subject)
        => Optional(DrawingUtilities.PixelsFromSvg(svg.Svg, width, height, premultiplyAlpha: false, System.Drawing.Color.Empty, svg.AdjustForDarkMode))
            .Filter(bytes => bytes.LongLength >= (long)width * height * sizeof(uint))
            .ToFin(Fault.Of(RhinoReason.Missing, subject))
            .Bind(rgba => EncodePng(rgba, width, height));

    private static Fin<byte[]> EncodePng(byte[] rgba, int width, int height)
        => Try.lift(() => {
            using SKImage? image = SKImage.FromPixelCopy(new SKImageInfo(width, height, SKColorType.Rgba8888, SKAlphaType.Unpremul), rgba);
            using SKData? encoded = image?.Encode(SKEncodedImageFormat.Png, 100);
            return Optional(encoded).Map(static data => data.ToArray()).ToFin(Fault.Of(RhinoReason.Declined, (width, height)));
        }).Run();

    // --- [RESOURCES]

    internal static string Stem(string id) {
        string slash = id.Replace('\\', '/');
        string trimmed = slash.StartsWith("icons/", StringComparison.OrdinalIgnoreCase) ? slash["icons/".Length..] : slash;
        string stem = trimmed.EndsWith(".svg", StringComparison.OrdinalIgnoreCase) ? trimmed[..^".svg".Length] : trimmed;
        return stem switch {
            var named when named.EndsWith(".dark", StringComparison.OrdinalIgnoreCase) => named[..^".dark".Length],
            var named when named.EndsWith("_darkmode", StringComparison.OrdinalIgnoreCase) => named[..^"_darkmode".Length],
            var named => named,
        };
    }

    private static IO<TImage> Cached<TImage>(IconResource icon, int width, int height, Func<bool, Fin<TImage>> build) where TImage : class
        => IO.lift(() => {
            bool dark = HostUtils.RunningInDarkMode;
            (Assembly owner, string key) = icon switch {
                IconResource.Embedded embedded => (embedded.Assembly, embedded.Id),
                IconResource.Host host => (typeof(ImageResources).Assembly, host.Id.ToString("D")),
            };
            Lazy<Fin<object>> entry = s_caches.GetOrCreateValue(owner).GetOrAdd((typeof(TImage), key, dark, width, height),
                static (resolved, factory) => new Lazy<Fin<object>>(() => factory(resolved.Dark).Map<object>(static image => image)), build);
            return entry.Value.Bind(value => Conversions.Cast<TImage>(value, icon));
        }).OnMainThread;

    private static IO<TImage> Rendered<TImage, TSize>(
        IconResource icon, System.Drawing.Size pixels, TSize hostSize, Func<Assets, ResourceCache<TImage, TSize>> fallback,
        Func<(string Svg, bool AdjustForDarkMode), Fin<TImage>> render) where TImage : class
        => Cached<TImage>(icon, pixels.Width, pixels.Height, dark => Fault.Unless(pixels.Width > 0 && pixels.Height > 0, RhinoReason.OutOfRange, pixels)
            .Bind(_ => ResolveSvg(icon, dark).Bind(render).BindFail(error => icon is IconResource.Host host
                ? FallbackHost(host, fallback, hostSize, error)
                : error)));

    private static Fin<TImage> FallbackHost<TImage, TSize>(IconResource.Host host, Func<Assets, ResourceCache<TImage, TSize>> cache, TSize size, Error prior) where TImage : class
        => Optional(ImageResources.SvgResourceFromId(host.Id))
            .Bind(resource => Optional(cache(Assets.Rhino).TryGet($"{typeof(ImageResources).Namespace}.Resources.svg.{resource.Item1}", size)))
            .ToFin(prior);

    private static Fin<(string Svg, bool AdjustForDarkMode)> ResolveSvg(IconResource icon, bool dark)
        => icon switch {
            IconResource.Embedded embedded => EmbeddedSvg(embedded, dark).ToFin(Fault.Of(RhinoReason.Missing, embedded)),
            IconResource.Host host => Optional(ImageResources.SvgFromResourceId(host.Id, darkMode: dark))
                .Map(static svg => (Svg: svg, AdjustForDarkMode: false))
                .ToFin(Fault.Of(RhinoReason.Missing, icon)),
        };

    private static Option<(string Svg, bool AdjustForDarkMode)> EmbeddedSvg(IconResource.Embedded icon, bool dark) {
        string stem = Stem(icon.Id);
        Option<(string, bool)> Read(bool adjust, params Seq<string> resources)
            => resources.Distinct().Choose(name => Optional(icon.Assembly.GetManifestResourceStream(name)).Map(stream => {
                using StreamReader reader = new(stream, Encoding.UTF8, detectEncodingFromByteOrderMarks: true);
                return (reader.ReadToEnd(), adjust);
            })).Head;
        return (dark ? Read(adjust: false, $"icons/{stem}.dark.svg", $"{stem}_darkmode.svg") : None) || Read(dark, $"icons/{stem}.svg", $"{stem}.svg", icon.Id);
    }
}
