using System.Text;
using Rasm.RhinoCommon.PlugIns;
using Rhino.Resources;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets.Styling;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DrawnIcons {
    extension(IconResource icon) {
        public Fin<Skia.Media.Icon> Drawn
            => icon switch {
                IconResource.Embedded { Assembly: var assembly, Stem: var stem } => Skia.Media.Icon.Embedded(assembly, stem),
                IconResource.Inline art => new Skia.Media.Icon.Art(art.Id.ToString("D"), Encoded(art.Svg)) { Dark = art.Dark.Map(Encoded) },
                IconResource.Host { Id: var id } => Optional(ImageResources.SvgFromResourceId(id, darkMode: false)).ToFin(Fault.Of(RhinoReason.Missing, icon))
                    .Map<Skia.Media.Icon>(light => new Skia.Media.Icon.Art(id.ToString("D"), Encoded(light)) {
                        Dark = Optional(ImageResources.SvgFromResourceId(id, darkMode: true)).Filter(svg => !string.Equals(light, svg, StringComparison.Ordinal)).Map(Encoded),
                    }),
            };
    }

    private static SKData Encoded(string svg) => SKData.CreateCopy(Encoding.UTF8.GetBytes(svg));
}
