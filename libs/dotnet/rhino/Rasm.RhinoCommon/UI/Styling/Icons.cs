using System.Buffers.Binary;
using System.Drawing.Imaging;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text;
using Eto.Forms;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.UI.Media;
using Rhino.Resources;
using Rhino.Runtime;
using Rhino.UI;
using SkiaSharp;

namespace Rasm.RhinoCommon.UI.Styling;

// --- [TYPES] ---------------------------------------------------------------------------

file enum IconKind {
    EtoFrames,
    DrawingBitmap,
    DrawingIcon,
}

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

file sealed record CacheKey(IconKind Kind, string Id, bool Dark, int Width, int Height);

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class AssemblyCache {
    private readonly Atom<(long Generation, HashMap<CacheKey, Lazy<Fin<object>>> Entries)> _state =
        Atom((0L, HashMap<CacheKey, Lazy<Fin<object>>>()));

    internal Lazy<Fin<object>> Read(long generation, CacheKey key, Func<Fin<object>> build)
        => _state.Swap(current => {
                HashMap<CacheKey, Lazy<Fin<object>>> entries = current.Generation == generation ? current.Entries : HashMap<CacheKey, Lazy<Fin<object>>>();
                return entries.Find(key).IsSome
                    ? (generation, entries)
                    : (generation, entries.Add(key, new Lazy<Fin<object>>(build, LazyThreadSafetyMode.ExecutionAndPublication)));
            })
            .Entries.Find(key)
            .IfNone(() => new Lazy<Fin<object>>(build, LazyThreadSafetyMode.ExecutionAndPublication));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Icons {
    private const int MaxIconSide = 256;
    private const int IcoHeaderSize = 22;
    private static readonly Atom<long> s_generation = Atom(0L);
    private static readonly ConditionalWeakTable<Assembly, AssemblyCache> s_caches = [];
    private static readonly Seq<float> s_scales = [1f, 2f];

    // --- [CACHE]

    public static IO<Unit> ClearCache => s_generation.SwapIO(static value => unchecked(value + 1L)).Map(unit);

    // --- [ETO]

    public static IO<Eto.Drawing.Icon> Frames(IconResource icon, IconSlot slot)
        => slot.Extent.Bind(extent => Cached(icon, IconKind.EtoFrames, extent, extent, dark => Fault.Unless(extent > 0, RhinoReason.OutOfRange, extent)
            .Bind(_ => ResolveSvg(icon, dark)
                .Bind(resolved => s_scales
                    .Traverse(scale => {
                        int side = (int)MathF.Ceiling(extent * scale);
                        return Optional(DrawingUtilities.PixelsFromSvg(resolved.Svg, side, side, premultiplyAlpha: false, System.Drawing.Color.Empty, resolved.AdjustForDarkMode))
                            .Filter(bytes => bytes.Length >= side * side * 4)
                            .ToFin(Fault.Of(RhinoReason.Missing, (side, side)))
                            .Bind(rgba => EncodePng(rgba, side, side))
                            .Bind(png => Try.lift(() => new Eto.Drawing.IconFrame(scale, new Eto.Drawing.Bitmap(png))).Run()
                                .MapFail(error => Fault.Of(RhinoReason.Failed, icon, inner: error)));
                    })
                    .As()
                    .Bind(frames => Try.lift(() => new Eto.Drawing.Icon([.. frames])).Run()
                        .MapFail(error => Fault.Of(RhinoReason.Failed, icon, inner: error))))
                .BindFail(error => icon is IconResource.Host host
                    ? FallbackHost(host, static assets => assets.Eto.Icons, new Eto.Drawing.Size(extent, extent), error)
                    : error))));

    public static IO<Unit> Themed(IconResource icon, IconSlot slot, Option<Control> owner, Action<Eto.Drawing.Icon> write)
        => RhinoAppearance.Applied(owner, Frames(icon, slot).Bind(frames => IO.lift(() => write(frames))));

    // --- [DRAWING]

    public static IO<System.Drawing.Bitmap> Raster(IconResource icon, IconSlot slot, Option<Control> owner) => slot.Device(owner).Bind(pixels => Raster(icon, pixels));

    internal static IO<System.Drawing.Bitmap> Raster(IconResource icon, System.Drawing.Size pixels)
        => Cached(icon, IconKind.DrawingBitmap, pixels.Width, pixels.Height, dark => Fault.Unless(pixels.Width > 0 && pixels.Height > 0, RhinoReason.OutOfRange, pixels)
            .Bind(_ => ResolveSvg(icon, dark)
                .Bind(resolved => Optional(DrawingUtilities.BitmapFromSvg(resolved.Svg, pixels.Width, pixels.Height, resolved.AdjustForDarkMode))
                    .ToFin(Fault.Of(RhinoReason.Missing, icon)))
                .BindFail(error => icon is IconResource.Host host
                    ? FallbackHost(host, static assets => assets.SystemDrawing.Bitmaps, pixels, error)
                    : error)));

    public static IO<System.Drawing.Icon> DrawingIcon(IconResource icon, IconSlot slot) => slot.Device(None).Bind(pixels => DrawingIcon(icon, pixels));

    internal static IO<System.Drawing.Icon> DrawingIcon(IconResource icon, System.Drawing.Size pixels)
        => Cached(icon, IconKind.DrawingIcon, pixels.Width, pixels.Height, dark => Fault.Unless(pixels.Width > 0 && pixels.Height > 0, RhinoReason.OutOfRange, pixels)
            .Bind(_ => ResolveSvg(icon, dark)
                .Bind(resolved => {
                    int width = int.Min(pixels.Width, MaxIconSide);
                    int height = int.Min(pixels.Height, MaxIconSide);
                    return Optional(DrawingUtilities.PixelsFromSvg(resolved.Svg, width, height, premultiplyAlpha: false, System.Drawing.Color.Empty, resolved.AdjustForDarkMode))
                        .Filter(bytes => bytes.Length >= width * height * 4)
                        .ToFin(Fault.Of(RhinoReason.Missing, icon))
                        .Bind(rgba => EncodePng(rgba, width, height))
                        .Bind(png => Try.lift(() => {
                            byte[] buffer = new byte[IcoHeaderSize + png.Length];
                            Span<byte> header = buffer.AsSpan(0, IcoHeaderSize);
                            BinaryPrimitives.WriteUInt16LittleEndian(header[0..2], 0);
                            BinaryPrimitives.WriteUInt16LittleEndian(header[2..4], 1);
                            BinaryPrimitives.WriteUInt16LittleEndian(header[4..6], 1);
                            header[6] = width >= MaxIconSide ? (byte)0 : (byte)width;
                            header[7] = height >= MaxIconSide ? (byte)0 : (byte)height;
                            header[8] = 0;
                            header[9] = 0;
                            BinaryPrimitives.WriteUInt16LittleEndian(header[10..12], 1);
                            BinaryPrimitives.WriteUInt16LittleEndian(header[12..14], 32);
                            BinaryPrimitives.WriteInt32LittleEndian(header[14..18], png.Length);
                            BinaryPrimitives.WriteInt32LittleEndian(header[18..22], IcoHeaderSize);
                            png.CopyTo(buffer, IcoHeaderSize);
                            using MemoryStream stream = new(buffer, writable: false);
                            return new System.Drawing.Icon(stream);
                        }).Run().MapFail(error => Fault.Of(RhinoReason.Failed, icon, inner: error)));
                })
                .BindFail(error => icon is IconResource.Host host
                    ? FallbackHost(host, static assets => assets.SystemDrawing.Icons, pixels, error)
                    : error)));

    // --- [PIXELS]

    internal static IO<SKImage> Pixels(System.Drawing.Bitmap bitmap)
        => (from rows in use(IO.lift(() => bitmap.LockBits(new System.Drawing.Rectangle(System.Drawing.Point.Empty, bitmap.Size), ImageLockMode.ReadOnly,
                    PixelFormat.Format32bppPArgb)), rows => IO.lift(() => bitmap.UnlockBits(rows)))
            let info = new SKImageInfo(bitmap.Width, bitmap.Height, SKColorType.Bgra8888, SKAlphaType.Premul)
            from image in IO.lift(() => Optional(SKImage.FromPixelCopy(info, rows.Scan0, rows.Stride)).ToFin(Fault.Of(RhinoReason.Missing, bitmap.Size)))
            select image).Bracket();

    private static Fin<byte[]> EncodePng(byte[] rgba, int width, int height)
        => Try.lift(() => {
            using SKImage? image = SKImage.FromPixelCopy(new SKImageInfo(width, height, SKColorType.Rgba8888, SKAlphaType.Unpremul), rgba);
            using SKData? encoded = image?.Encode(SKEncodedImageFormat.Png, 100);
            return Optional(encoded).Map(static data => data.ToArray()).ToFin(Fault.Of(RhinoReason.Declined, (width, height)));
        }).Run().Bind(identity);

    // --- [RESOURCES]

    internal static string Stem(string id)
        => (id.Replace('\\', '/') switch {
            var slash when slash.StartsWith("icons/", StringComparison.OrdinalIgnoreCase) => slash["icons/".Length..],
            var slash => slash,
        } switch {
            var trimmed when trimmed.EndsWith(".svg", StringComparison.OrdinalIgnoreCase) => trimmed[..^".svg".Length],
            var trimmed => trimmed,
        }) switch {
            var named when named.EndsWith(".dark", StringComparison.OrdinalIgnoreCase) => named[..^".dark".Length],
            var named when named.EndsWith("_darkmode", StringComparison.OrdinalIgnoreCase) => named[..^"_darkmode".Length],
            var named => named,
        };

    private static IO<TImage> Cached<TImage>(IconResource icon, IconKind kind, int width, int height, Func<bool, Fin<TImage>> build) where TImage : class
        => IO.lift(() => {
            bool dark = HostUtils.RunningInDarkMode;
            long generation = s_generation.Value;
            (Assembly owner, string key) = icon switch {
                IconResource.Embedded embedded => (embedded.Assembly, embedded.Id),
                IconResource.Host host => (typeof(ImageResources).Assembly, host.Id.ToString("D")),
            };
            AssemblyCache store = s_caches.GetValue(owner, static _ => new AssemblyCache());
            CacheKey entryKey = new(kind, key, dark, width, height);
            Lazy<Fin<object>> entry = store.Read(generation, entryKey, () => build(dark).Map(static object (image) => image));
            return entry.Value.Bind(value => Conversions.Cast<TImage>(value, icon));
        }).OnMainThread;

    private static Fin<TImage> FallbackHost<TImage, TSize>(IconResource.Host host, Func<Assets, ResourceCache<TImage, TSize>> cache, TSize size, Error prior) where TImage : class
        => Optional(ImageResources.SvgResourceFromId(host.Id))
            .Bind(resource => Optional(cache(Assets.Rhino).TryGet($"{typeof(ImageResources).Namespace}.Resources.svg.{resource.Item1}", size)))
            .ToFin(prior);

    private static Fin<(string Svg, bool AdjustForDarkMode)> ResolveSvg(IconResource icon, bool dark)
        => icon switch {
            IconResource.Embedded embedded => (dark
                    ? Seq($"icons/{Stem(embedded.Id)}.dark.svg", $"{Stem(embedded.Id)}_darkmode.svg")
                    : Seq<string>())
                .Choose(name => ReadManifestText(embedded.Assembly, name).Map(static svg => (Svg: svg, AdjustForDarkMode: false)))
                .Head
                .Match(
                    Some: Fin.Succ,
                    None: () => Seq($"icons/{Stem(embedded.Id)}.svg", $"{Stem(embedded.Id)}.svg", embedded.Id)
                        .Distinct(StringComparer.Ordinal)
                        .Choose(name => ReadManifestText(embedded.Assembly, name).Map(svg => (Svg: svg, AdjustForDarkMode: dark)))
                        .Head
                        .ToFin(Fault.Of(RhinoReason.Missing, embedded))),
            IconResource.Host host => Optional(ImageResources.SvgFromResourceId(host.Id, darkMode: dark))
                .Map(static svg => (Svg: svg, AdjustForDarkMode: false))
                .ToFin(Fault.Of(RhinoReason.Missing, icon)),
        };

    private static Option<string> ReadManifestText(Assembly assembly, string resource)
        => Optional(assembly.GetManifestResourceStream(resource)).Map(static stream => {
            using Stream held = stream;
            using StreamReader reader = new(held, Encoding.UTF8, detectEncodingFromByteOrderMarks: true);
            return reader.ReadToEnd();
        });
}
