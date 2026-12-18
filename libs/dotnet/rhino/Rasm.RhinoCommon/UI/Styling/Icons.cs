using System.Drawing.Imaging;
using System.Reflection;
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

// --- [MODELS] --------------------------------------------------------------------------

public closed record IconResource {
    public const string Mark = "mark";

    internal static IconResource Presets { get; } = new Embedded(typeof(IconResource).Assembly, "presets.svg");

    internal static IconResource Options { get; } = new Embedded(typeof(IconResource).Assembly, "options.svg");

    public static Option<IconResource> PlugIn(Assembly plugIn) {
        string resource = $"{Mark}.svg";
        return Optional(plugIn.GetManifestResourceInfo(resource)).Map<IconResource>(_ => new Embedded(plugIn, resource));
    }

    public Fin<Icon> Drawn
        => this switch {
            Embedded { Assembly: var assembly, Id: var id } => Icon.Embedded(assembly, Path.GetFileNameWithoutExtension(id)),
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
        => slot.Extent.Bind(extent => Found(icon, static assets => assets.Eto.Icons, new Eto.Drawing.Size(extent, extent)));

    public static IO<Unit> Themed(IconResource icon, IconSlot slot, Option<Control> owner, Action<Eto.Drawing.Icon> write)
        => RhinoAppearance.Applied(owner, Frames(icon, slot).Bind(frames => IO.lift(() => write(frames))));

    // --- [DRAWING]

    public static IO<System.Drawing.Bitmap> Raster(IconResource icon, IconSlot slot, Option<Control> owner) => slot.Device(owner).Bind(pixels => Raster(icon, pixels));

    internal static IO<System.Drawing.Bitmap> Raster(IconResource icon, System.Drawing.Size pixels) => Found(icon, static assets => assets.SystemDrawing.Bitmaps, pixels);

    public static IO<System.Drawing.Icon> DrawingIcon(IconResource icon, IconSlot slot) => slot.Device(None).Bind(pixels => DrawingIcon(icon, pixels));

    internal static IO<System.Drawing.Icon> DrawingIcon(IconResource icon, System.Drawing.Size pixels) => Found(icon, static assets => assets.SystemDrawing.Icons, pixels);

    // --- [RESOURCES]

    private static IO<TImage> Found<TImage, TSize>(IconResource icon, Func<Assets, ResourceCache<TImage, TSize>> cache, TSize size) where TImage : class
        => IO.lift(() => (icon switch {
            IconResource.Embedded embedded => Optional(cache(Assets.Get(embedded.Assembly)).TryGet(embedded.Id, size)),
            IconResource.Host host => Optional(ImageResources.SvgResourceFromId(host.Id))
                .Bind(resource => Optional(cache(Assets.Rhino).TryGet($"{typeof(ImageResources).Namespace}.Resources.svg.{resource.Item1}", size))),
        }).ToFin(Fault.Of(RhinoReason.Missing, icon))).OnMainThread;

    internal static IO<SKImage> Pixels(System.Drawing.Bitmap bitmap)
        => (from rows in use(IO.lift(() => bitmap.LockBits(new System.Drawing.Rectangle(System.Drawing.Point.Empty, bitmap.Size), ImageLockMode.ReadOnly,
                    PixelFormat.Format32bppPArgb)), rows => IO.lift(() => bitmap.UnlockBits(rows)))
            let info = new SKImageInfo(bitmap.Width, bitmap.Height, SKColorType.Bgra8888, SKAlphaType.Premul)
            from image in IO.lift(() => Optional(SKImage.FromPixelCopy(info, rows.Scan0, rows.Stride)).ToFin(Fault.Of(RhinoReason.Missing, bitmap.Size)))
            select image).Bracket();
}
