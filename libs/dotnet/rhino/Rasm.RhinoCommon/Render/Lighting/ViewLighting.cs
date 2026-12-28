using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;

namespace Rasm.RhinoCommon.Render.Lighting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record RealtimeView(bool Effects, bool Raytraced);

public sealed record ViewLighting(ViewportTarget Target, string Name, (Guid Id, string Name) Mode, ViewportStyle Style) {
    public Option<RealtimeView> Realtime { get; init; }

    public static IO<Seq<ViewLighting>> Read(RhinoDoc doc, ViewportSet views)
        => Viewports.Resolve(doc, views).Bind(ports => ports.Filter(static port => port.Detail.IsSome || port.View is not RhinoPageView).MapM(Read))
            .Map(static read => read.Filter(static view => view.Realtime.IsSome || view.Style.Front.Source != Some(ViewportFaceSource.Culled)).Strict()).Bracket().OnMainThread;

    private static IO<ViewLighting> Read(ViewportRef port)
        => (from mode in use(Calls.Of(() => port.Viewport.DisplayMode))
            from style in ViewportStyle.Read(mode)
            from raytraced in mode.Id == DisplayModeDescription.RaytracedId ? IO.pure(Some(value: true))
                : Conversions.Present(mode.DisplayAttributes.RealtimeDisplayId).Traverse(static id => DisplayModes.With(DisplayModeDescription.RaytracedId,
                    traced => IO.lift(() => traced.DisplayAttributes.RealtimeDisplayId == id))).As()
            select new ViewLighting(port.Target, port.View is RhinoPageView page ? $"{page.PageName}: {port.Viewport.Name}" : port.Viewport.Name,
                (mode.Id, mode.LocalName), style) {
                Realtime = raytraced.Map(cycles => new RealtimeView(port.View.RealtimeDisplayMode is not { PostEffectsOn: false }, cycles)),
            }).Bracket();

    // --- [COMPARISON]

    public PictureLighting Shows(PictureLighting model) => model.Through(Style, Realtime);

    public Seq<LightingDifference> Differences(PictureLighting model, PictureLighting rendered) {
        PictureLighting shown = Shows(model);
        Seq<LightingDifference> found = toSeq(LightingAspect.Items)
            .Choose(aspect => aspect.Compare(Name, shown, rendered).Map(statement => new LightingDifference(aspect, statement))).Strict();
        return found.Find(static difference => difference.Aspect.Decides).Map(static difference => Seq(difference)).IfNone(found);
    }

    public Remedy Matching(RhinoDoc doc, LightingAspect aspect, PictureLighting rendered)
        => aspect.Follow.Filter(_ => !aspect.Decides).Match(
            Some: follow => new Remedy(LocalText.Of("Let display mode {0} follow the model", Mode.Name).Local, DisplayModes.Edit([Mode.Id], follow(rendered).Appearance())),
            None: () => (aspect.Decides, Realtime.IsSome && aspect != LightingAspect.LightShadows) switch {
                (true, _) => new Remedy(LocalText.Of("Show {0} in Rendered", Name).Local, DisplayModes.Of(doc, Target).Write(DisplayModeDescription.RenderedId)),
                (false, false) => new Remedy(LocalText.Of("Show {0} in Raytraced", Name).Local, DisplayModes.Of(doc, Target).Write(DisplayModeDescription.RaytracedId)),
                (false, true) => new Remedy(LocalText.Of("Turn on post effects in {0}", Name).Local, Viewports.With(doc, Target, static port =>
                    IO.lift(() => Optional(port.View.RealtimeDisplayMode).Iter(static drawn => drawn.PostEffectsOn = true)))),
            });
}
