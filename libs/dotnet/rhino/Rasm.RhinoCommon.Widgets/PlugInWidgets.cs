using System.ComponentModel;
using System.Text;
using Rasm.Editing;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rhino.UI;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PlugInWidgets {
    extension(PointRequest request) {
        [Description("Draws a widget made from where the pointer is, over the model or among its objects")]
        public PointRequest Previewed(Func<PointPick, Widget> preview, bool inModelPass = false)
            => request.Opened((doc, held) =>
                from pointed in atomIO(Option<PointPick>.None)
                from shown in new WidgetDefinition<Atom<Option<PointPick>>>(state => state.Value.Value.Filter(static pick => pick.Point.IsValid).Map(preview).IfNone(Widget.Empty))
                    .Show(new WidgetSource<Atom<Option<PointPick>>>.State(StateSource.Held(pointed), new WidgetHost.Drawn(doc)))
                let followed = held.OnMouseMove((PointPick pick) => pointed.ValueIO.Bind(previous => when(previous != Some(pick),
                    pointed.SwapIO(_ => Some(pick)).Bind(_ => shown.Refreshed).Map(static _ => unit)).As()))
                select inModelPass
                    ? followed.OnPostDrawObjects((args, _) => shown.Draw(args.Display))
                    : followed.OnDynamicDraw((args, _) => shown.Draw(args.Display)));
    }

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
