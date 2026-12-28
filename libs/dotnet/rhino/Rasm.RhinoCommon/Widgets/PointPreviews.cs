using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.Skia.Editing;

namespace Rasm.RhinoCommon.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PointPreviews {
    extension(PointRequest request) {
        public PointRequest Previewed(Func<PointMove, Widget> preview, bool inModelPass = false)
            => request with {
                Handlers = request.Handlers.Add(PointHandler.Opened(doc =>
                    from pointed in atomIO(Option<PointMove>.None)
                    from shown in new WidgetDefinition<Atom<Option<PointMove>>>(state => state.Value.Value.Filter(static move => move.At.IsValid).Map(preview).IfNone(Widget.Empty))
                        .Show(new WidgetSource<Atom<Option<PointMove>>>.State(StateSource.Held(pointed), new WidgetHost.Drawn(doc)))
                    select Seq(
                        PointHandler.MouseMove(move => pointed.ValueIO.Bind(previous => when(previous != Some(move),
                            pointed.SwapIO(_ => Some(move)).Bind(_ => shown.Refreshed).Map(static _ => unit)).As())),
                        inModelPass
                            ? PointHandler.PostDraw((args, _) => shown.Draw(args.Display))
                            : PointHandler.DynamicDraw((args, _) => shown.Draw(args.Display))))),
            };
    }
}
