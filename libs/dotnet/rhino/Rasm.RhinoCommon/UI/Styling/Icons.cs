using System.Reflection;
using System.Text;
using Eto.Forms;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Settings;
using Rasm.Traversals;
using Rasm.UI.Media;
using Rhino.Resources;
using Rhino.Runtime;
using Rhino.UI;
using SkiaSharp;

namespace Rasm.RhinoCommon.UI.Styling;

// --- [MODELS] --------------------------------------------------------------------------

public closed record IconResource {
    public const string Mark = "mark";

    private const string Svg = ".svg";
    private const string Shaded = "_darkmode";

    internal static IconResource Presets { get; } = new Embedded(typeof(IconResource).Assembly, $"presets{Svg}");

    internal static IconResource Options { get; } = new Embedded(typeof(IconResource).Assembly, $"options{Svg}");

    public static Option<IconResource> PlugIn(Assembly plugIn)
        => Optional(plugIn.GetManifestResourceInfo($"{Mark}{Svg}")).Map(_ => (IconResource)new Embedded(plugIn, $"{Mark}{Svg}"));

    public Fin<Icon> Drawn
        => this switch {
            Embedded { Assembly: var assembly, Id: var id } => Read(assembly, id).ToFin(Fault.Of(RhinoReason.Missing, this)).Map(light => (Icon)new Icon.Art($"{assembly.GetName().Name}/{id}", light) {
                Dark = Read(assembly, $"{Path.GetFileNameWithoutExtension(id)}{Shaded}{Path.GetExtension(id)}"),
            }),
            Host { Id: var id } => Optional(ImageResources.SvgFromResourceId(id, darkMode: false)).ToFin(Fault.Of(RhinoReason.Missing, this)).Map(light => (Icon)new Icon.Art(id.ToString(), Encoded(light)) {
                Dark = Optional(ImageResources.SvgFromResourceId(id, darkMode: true)).Map(Encoded),
            }),
        };

    private static Option<SKData> Read(Assembly assembly, string name) {
        using Stream? stream = assembly.GetManifestResourceStream(name);
        return Optional(stream).Map(SKData.Create);
    }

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
    public static readonly IconSlot Application = new(IO.pure(256), None);

    public IO<int> Extent { get; }

    private Option<IO<System.Drawing.Size>> Native { get; }

    internal IO<System.Drawing.Size> Square => Extent.Map(static extent => new System.Drawing.Size(extent, extent));

    internal IO<System.Drawing.Size> Device(Option<Control> owner)
        => Native.Filter(_ => owner.IsNone).IfNone(() =>
            from extent in Extent
            from scale in IO.lift(() => owner.Bind(static control => Optional(control.ParentWindow)).IfNone(static () => RhinoEtoApp.MainWindow).LogicalPixelSize)
            let side = (int)MathF.Ceiling(extent * scale)
            select new System.Drawing.Size(side, side));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Icons {

    // --- [ETO]

    public static IO<Eto.Drawing.Icon> Frames(IconResource icon, IconSlot slot)
        => slot.Extent.Bind(extent => Found(
            icon,
            static assembly => assembly.EtoAssets().Icons,
            static (id, size) => ImageResources.CreateEtoIcon(id, size.Width, size.Height, adjustForDarkMode: true),
            new Eto.Drawing.Size(extent, extent)));

    internal static IO<HashMap<IconResource, Eto.Drawing.Icon>> Frames(Seq<IconResource> icons, IconSlot slot)
        => toSeq(toHashSet(icons)).MapM(icon => Frames(icon, slot).Map(frames => (icon, frames))).Map(static framed => toHashMap(framed));

    public static IO<Unit> Themed(IconResource icon, IconSlot slot, Option<Control> owner, Action<Eto.Drawing.Icon> write)
        => RhinoAppearance.Applied(owner, Frames(icon, slot).Bind(frames => IO.lift(() => write(frames))));

    // --- [DRAWING]

    public static IO<System.Drawing.Bitmap> Raster(IconResource icon, IconSlot slot, Option<Control> owner) => slot.Device(owner).Bind(pixels => Raster(icon, pixels));

    internal static IO<System.Drawing.Bitmap> Raster(IconResource icon, System.Drawing.Size pixels)
        => Found(
            icon,
            static assembly => assembly.SystemDrawingAssets().Bitmaps,
            static (id, size) => ImageResources.CreateBitmap(id, size.Width, size.Height, adjustForDarkMode: true),
            pixels);

    public static IO<System.Drawing.Icon> DrawingIcon(IconResource icon, IconSlot slot) => slot.Device(None).Bind(pixels => DrawingIcon(icon, pixels));

    internal static IO<System.Drawing.Icon> DrawingIcon(IconResource icon, System.Drawing.Size pixels)
        => Found(icon, static assembly => assembly.SystemDrawingAssets().Icons, static (_, _) => null, pixels);

    // --- [RESOURCES]

    private static IO<TImage> Found<TImage, TSize>(IconResource icon, Func<Assembly, ResourceCache<TImage, TSize>> cache, Func<Guid, TSize, TImage?> host, TSize size) where TImage : class
        => IO.lift(() => Optional(icon switch {
            IconResource.Embedded { Assembly: var assembly, Id: var id } => cache(assembly).TryGet(id, size),
            IconResource.Host { Id: var id } => host(id, size),
        }).ToFin(Fault.Of(RhinoReason.Missing, icon)));
}
