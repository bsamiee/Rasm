using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport;
using Rasm.UI.Interfaces;
using Rhino;
using Rhino.DocObjects;
using Rhino.Input.Custom;

namespace Darkroom.Interface;

internal static class SceneLighting {
    internal static Command<DarkroomState> Choose { get; } = Row.Run<DarkroomState>(Word("SceneLight.Aim"), static room =>
        Picking(room.Document, from lamp in Selected(room.Document)
            from target in Prompt.Of(Word("SceneLight.PickTarget"), new PointRequest {
                Base = lamp.Beam.Origin,
                Faces = Some<Func<FaceHit, bool>>(hit => hit.Object.Id != lamp.Id),
            }, pick => IO.lift(Fault.Unless(pick.View.Exists(static view => view.Space == Space.Model), RhinoReason.Invalid, pick.Point))
                .Map(_ => pick.Point)).Ask(room.Document)
            from aimed in Applied(room.Document, lamp.Id, target)
            select unit)) with {
        Shown = static room => room.CanRender && !room.Run.Paused,
    };

    internal static Command<DarkroomState> AimAtSample { get; } = Row.Run<DarkroomState>(Word("SceneLight.AimSample"), static room =>
        Picking(room.Document, from sample in IO.lift(Sample(room).ToFin(Fault.Of(RhinoReason.Unavailable, nameof(AimAtSample))))
            from lamp in Selected(room.Document)
            from changes in DocumentEvents.Diff(room.Document, sample.Stamp)
            from current in IO.lift(() => Fault.Unless(Aligned(changes) && sample.Unit == room.Document.ModelUnits, RhinoReason.Mismatched, sample.Target)).OnMainThread
            from aimed in Applied(room.Document, lamp.Id, sample.Target)
            select unit)) with {
        Shown = static room => room.CanRender && !room.Run.Paused && Sample(room).IsSome,
    };

    internal static bool HasOlderPicture(DarkroomState room)
        => room.Picture.Frame.IsSome && room.Picture.Active.IsNone && room.Picture.Changes.Scene.HasFlag(SceneInvalidation.Light);

    private static Option<(Point3d Target, DocumentStamp Stamp, LengthUnit Unit)> Sample(DarkroomState room)
        => from frame in room.Picture.Frame
           from stamp in frame.Stamp
           where !room.Walking && Aligned(room.Picture.Changes) && frame.Camera.Unit == room.Document.ModelUnits
               && Optional(room.Document.Views.ActiveView?.ActiveViewport).Exists(static viewport => Viewports.SpaceIn(Some(viewport)) == Space.Model)
           from target in frame.SurfaceAt(room.View.Spot)
           select (target, stamp, frame.Camera.Unit);

    private static bool Aligned(DocumentChanges changes)
        => changes.Objects.IsEmpty && (changes.Scene & (SceneInvalidation.Clipping | SceneInvalidation.Ground)) == SceneInvalidation.None;

    private static IO<(Guid Id, LightAim Beam)> Selected(RhinoDoc doc)
        => Prompt.Of(Word("SceneLight.PickLight"), new ObjectRequest(ObjectType.Light) {
            Scope = SelectionScope.None,
            PreSelect = false,
            DeselectAllBeforePostSelect = false,
            UnselectObjectsOnExit = true,
            Filter = Some<GetObjectGeometryFilter>(static (item, geometry, _) => item is LightObject {
                IsReference: false, IsLocked: false, Attributes.Space: ActiveSpace.ModelSpace,
            }
                && geometry is Light light && LightAim.Of(light).IsSome),
        }, refs => IO.lift((from held in refs.Head
            from light in Optional(held.Light())
            from beam in LightAim.Of(light)
            select (held.ObjectId, beam)).ToFin(Fault.Of(RhinoReason.Missing, nameof(LightObject))))).Ask(doc);

    private static IO<Unit> Applied(RhinoDoc doc, Guid lamp, Point3d target)
        => Commits.Commit(doc, Word("SceneLight.Aim"), Lights.AimAt(doc, lamp, target), new Redraw.AllViews()).Map(static _ => unit);

    private static IO<Unit> Picking(RhinoDoc doc, IO<Unit> work)
        => DarkroomState.PickingCamera(doc, MainLoop.Turn >> IO.lift(() => RhinoApp.SetFocusToMainWindow(doc)).OnMainThread >> work);

    private static string Word(string key) => DarkroomWords.Write(LocalText.Culture, key);
}
