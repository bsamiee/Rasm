using System.ComponentModel;
using Rasm.Editing;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.Widgets.Hosts;

namespace Rasm.RhinoCommon.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PointPreviews {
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
}
