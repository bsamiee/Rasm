using System.Collections.Generic;
using System.Reflection;
using System.Runtime.CompilerServices;
using Eto.Drawing;
using Eto.Forms;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Storage.Digests;
using Rhino.Resources;
using Rhino.Runtime;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI.Styling;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record IconResource {
    public sealed record Embedded(Assembly Assembly, string Id) : IconResource {
        public string Stem {
            get {
                string slash = Id.Replace('\\', '/');
                string trimmed = slash.StartsWith("icons/", StringComparison.OrdinalIgnoreCase) ? slash["icons/".Length..] : slash;
                string stem = trimmed.EndsWith(".svg", StringComparison.OrdinalIgnoreCase) ? trimmed[..^".svg".Length] : trimmed;
                return stem switch {
                    var named when named.EndsWith(".dark", StringComparison.OrdinalIgnoreCase) => named[..^".dark".Length],
                    var named when named.EndsWith("_darkmode", StringComparison.OrdinalIgnoreCase) => named[..^"_darkmode".Length],
                    var named => named,
                };
            }
        }
    }

    public sealed record Host(Guid Id) : IconResource;

    public sealed record Inline(string Svg, Option<string> Dark = default) : IconResource {
        public Guid Id => ContentKeys.Of(nameof(Inline), stream => stream.Text(Svg).Rows(Dark.ToSeq(), static (held, svg) => held.Text(svg))).Id;
    }

    public const string Mark = "mark";

    public static Option<IconResource> PlugIn(Assembly plugIn) {
        string bare = $"{Mark}.svg";
        string nested = $"icons/{Mark}.svg";
        return Optional(plugIn.GetManifestResourceInfo(bare)).Map<IconResource>(_ => new Embedded(plugIn, bare))
            || Optional(plugIn.GetManifestResourceInfo(nested)).Map<IconResource>(_ => new Embedded(plugIn, nested));
    }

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

    public IO<System.Drawing.Size> Square => Extent.Map(static extent => new System.Drawing.Size(extent, extent));

    public IO<System.Drawing.Size> Device(Option<Control> owner)
        => Native.Filter(_ => owner.IsNone && Application.Instance is not null).IfNone(() =>
            from extent in Extent
            from scale in RhinoAppearance.Scale(owner)
            let side = (int)MathF.Ceiling(extent * scale)
            select new System.Drawing.Size(side, side));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Icons {
    private static class Cache<T> where T : class, IDisposable {
        internal static readonly ConditionalWeakTable<HostSession, Dictionary<(IconResource Icon, bool Dark, System.Drawing.Size Size), T>> s_images = [];
    }

    public static IO<Unit> ClearCache
        => IO.lift(static () => {
            Cache<Icon>.s_images.Clear();
            Cache<System.Drawing.Bitmap>.s_images.Clear();
            Cache<System.Drawing.Icon>.s_images.Clear();
        }).OnMainThread;

    // --- [ETO]

    public static IO<Icon> Frames(IconResource icon, IconSlot slot)
        => slot.Extent.Bind(extent => Rendered(icon, new(extent, extent), new Size(extent, extent), static assets => assets.Eto.Icons, svg =>
            Optional(ImageResources.CreateEtoIcon(svg.Svg, extent, extent, svg.AdjustForDarkMode)).ToFin(Fault.Of(RhinoReason.Missing, icon))));

    public static IO<Unit> Themed(IconResource icon, IconSlot slot, Option<Control> owner, Action<Icon> write)
        => RhinoAppearance.Applied(owner, Frames(icon, slot).Bind(frames => IO.lift(() => write(frames))));

    // --- [DRAWING]

    public static IO<System.Drawing.Bitmap> Raster(IconResource icon, IconSlot slot, Option<Control> owner) => slot.Device(owner).Bind(pixels => Raster(icon, pixels));

    public static IO<System.Drawing.Bitmap> Raster(IconResource icon, System.Drawing.Size pixels)
        => Rendered(icon, pixels, pixels, static assets => assets.SystemDrawing.Bitmaps, svg => Pictured(icon, pixels, svg));

    public static IO<System.Drawing.Icon> DrawingIcon(IconResource icon, IconSlot slot) => slot.Device(None).Bind(pixels => DrawingIcon(icon, pixels));

    public static IO<System.Drawing.Icon> DrawingIcon(IconResource icon, System.Drawing.Size pixels)
        => Rendered(icon, pixels, pixels, static assets => assets.SystemDrawing.Icons, svg => Pictured(icon, pixels, svg).Map(static picture => {
            using (picture) return System.Drawing.Icon.FromHandle(picture.GetHicon());
        }));

    private static Fin<System.Drawing.Bitmap> Pictured(IconResource icon, System.Drawing.Size pixels, (string Svg, bool AdjustForDarkMode) svg)
        => Optional(DrawingUtilities.BitmapFromSvg(svg.Svg, pixels.Width, pixels.Height, svg.AdjustForDarkMode)).ToFin(Fault.Of(RhinoReason.Missing, icon));

    // --- [RESOURCES]

    private static IO<TImage> Rendered<TImage, TSize>(
        IconResource icon, System.Drawing.Size pixels, TSize hostSize, Func<Assets, ResourceCache<TImage, TSize>> fallback,
        Func<(string Svg, bool AdjustForDarkMode), Fin<TImage>> render) where TImage : class, IDisposable
        => IO.lift(() => {
            bool dark = HostUtils.RunningInDarkMode;
            IO<TImage> make = IO.lift(() => Fault.Unless(pixels.Width > 0 && pixels.Height > 0, RhinoReason.OutOfRange, pixels)
                .Bind(_ => ResolveSvg(icon, dark)).Bind(render));
            IO<TImage> rendered = Session.Current.ToOption().Match(
                Some: session => {
                    Dictionary<(IconResource, bool, System.Drawing.Size), TImage> cache = Cache<TImage>.s_images.GetOrCreateValue(session);
                    return cache.TryGetValue((icon, dark, pixels), out TImage? held)
                        ? IO.pure(held)
                        : Scopes.Acquired(make, static image => IO.lift(image.Dispose).OnMainThread)
                            .Map(image => cache[(icon, dark, pixels)] = image).Scoped();
                },
                None: () => make);
            return icon is IconResource.Host host
                ? rendered | @catch(static error => !error.Is(Errors.Cancelled), error => IO.lift(() =>
                    Optional(ImageResources.SvgResourceFromId(host.Id))
                        .Bind(resource => Optional(fallback(Assets.Rhino).TryGet($"{typeof(ImageResources).Namespace}.Resources.svg.{resource.Item1}", hostSize)))
                        .ToFin(error)))
                : rendered;
        }).Flatten().OnMainThread;

    private static Fin<(string Svg, bool AdjustForDarkMode)> ResolveSvg(IconResource icon, bool dark)
        => icon switch {
            IconResource.Embedded embedded => EmbeddedSvg(embedded, dark).ToFin(Fault.Of(RhinoReason.Missing, embedded)),
            IconResource.Inline art => dark ? art.Dark.Map(static svg => (svg, false)).IfNone((art.Svg, true)) : (art.Svg, false),
            IconResource.Host host => Optional(ImageResources.SvgFromResourceId(host.Id, darkMode: dark))
                .Map(static svg => (Svg: svg, AdjustForDarkMode: false))
                .ToFin(Fault.Of(RhinoReason.Missing, icon)),
        };

    private static Option<(string Svg, bool AdjustForDarkMode)> EmbeddedSvg(IconResource.Embedded icon, bool dark) {
        string stem = icon.Stem;
        Option<(string, bool)> Read(bool adjust, params Seq<string> resources)
            => resources.Distinct().Choose(name => Optional(ImageResources.SvgFromResourceId(name, icon.Assembly)).Map(svg => (svg, adjust))).Head;
        return (dark ? Read(adjust: false, $"icons/{stem}.dark.svg", $"{stem}_darkmode.svg") : None) || Read(dark, $"icons/{stem}.svg", $"{stem}.svg", icon.Id);
    }
}
