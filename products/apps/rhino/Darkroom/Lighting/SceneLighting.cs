using System.Drawing;
using System.Globalization;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Viewport;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Traversals;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Geometry.Intersect;
using Rhino.Input.Custom;
using Rhino;
using Wacton.Unicolour;

namespace Darkroom.Lighting;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record LightPlacement(Point3d Origin, Func<Point3d, Fin<LightShape>> At) {
    public Guide Guide { get; init; } = new();
    public bool SnapToSurface { get; init; }
    public Func<LightShape, Option<string>> Readout { get; init; } = static _ => None;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SceneLighting {
    internal static Command<Workspace> AimAtSample { get; } = Row.Run<Workspace>(Word(LocalText.Culture, "AimSample"), static workspace =>
        Picking(workspace, from sample in IO.lift(Sample(workspace).ToFin(Fault.Of(RhinoReason.Unavailable, nameof(AimAtSample))))
                           from lamp in Selected(workspace, aiming: true)
                           from changes in DocumentEvents.Diff(workspace.Document, sample.Stamp)
                           from current in IO.lift(() => Fault.Unless(Aligned(changes, sample.Ray, workspace.Document.ModelAbsoluteTolerance)
                               && sample.Unit == workspace.Document.ModelUnits, RhinoReason.Mismatched, sample.Ray.To)).OnMainThread
                           from aimed in Committed(workspace.Document, "Aim", Lights.AimAt(workspace.Document, lamp.Id, sample.Ray.To))
                           select unit))
        with { Shown = static workspace => CanEdit(workspace) && Sample(workspace).IsSome };

    internal static StateSource<Seq<LightState>> Source(RhinoDoc doc)
        => new(Lights.Read(doc).Map(static lights => Seq(lights)), (DocumentEvents.LightsChanged.In(doc).Signal() + DocumentEvents.LayersChanged.In(doc).Signal()
            + DocumentEvents.UndoRedone.In(doc).Choose(static args => Conversions.Present(args.IsEndUndo || args.IsEndRedo, unit))).PerTurn().Signal().Feed,
            commit => from before in Lights.Read(doc)
                      from after in IO.lift(() => commit.Change(before))
                      let prior = toHashMap(before.Map(static lamp => (lamp.Id, lamp)))
                      let changed = after.Choose(next => prior.Find(next.Id).Filter(old => old.Editable && (old.Spec != next.Spec || old.Solo != next.Solo))
                          .Map(old => (Old: old, Next: next))).Strict()
                      from written in when(!changed.IsEmpty, Commits.Commit(doc, commit.Name, changed.IterM(lamp =>
                          when(lamp.Old.Spec != lamp.Next.Spec, Lights.Put(doc, Some(lamp.Next.Id), lamp.Next.Spec).Map(unit)).As()
                          >> when(lamp.Old.Solo != lamp.Next.Solo, Lights.Solo(doc, lamp.Next.Id, lamp.Next.Solo)).As()), new Redraw.AllViews()).Map(unit)).As()
                      select unit);

    internal static Option<LightState> Focused(Workspace workspace)
        => workspace.View.SceneLight.Bind(id => workspace.SceneLights.Find(light => light.Id == id));

    internal static IO<Unit> Focus(RhinoDoc doc, Option<Guid> light)
        => Workspace.Write(doc, view => view with {
            SceneLight = light,
            ViewportComparison = light.IsSome ? None : view.ViewportComparison,
        });

    internal static bool CanEdit(Workspace workspace) => workspace.CanRender && !workspace.Run.Paused && InModel(workspace.Document);

    internal static bool InModel(RhinoDoc doc)
        => Optional(doc.Views.ActiveView?.ActiveViewport).Exists(static port => Viewports.SpaceIn(Some(port)) == Space.Model);

    internal static bool ShowsLighting(RhinoDoc doc) {
        using DisplayModeDescription? mode = doc.Views.ActiveView?.ActiveViewport.DisplayMode;
        return mode is not null && (mode.Id == DisplayModeDescription.RaytracedId
            || mode.DisplayAttributes.LightingScheme is DisplayPipelineAttributes.LightingSchema.SceneLighting);
    }

    internal static IO<Unit> Preview(Workspace workspace)
        => Viewports.With(workspace.Document, new ViewportTarget.Active(), view =>
            Commits.Drawn(workspace.Document, new Redraw.View(view.View), DisplayModes.Select(view.Viewport, DisplayModeDescription.RenderedId)));

    internal static bool HasOlderPicture(Workspace workspace)
        => workspace.Picture.Frame.IsSome && workspace.Picture.Active.IsNone && (workspace.Picture.Changes.Scene &
            (SceneInvalidation.Light | SceneInvalidation.Environment | SceneInvalidation.Sun | SceneInvalidation.Skylight)) is not SceneInvalidation.None;

    internal static string Word(CultureInfo culture, string key) => Wording.Write(culture, $"SceneLight.{key}");

    internal static IO<Unit> Find(Workspace workspace)
        => Picking(workspace, Selected(workspace, aiming: false).Bind(lamp => Focus(workspace.Document, Some(lamp.Id))));

    internal static IO<Unit> Edit(Workspace workspace, LightState lamp, string label,
        Func<LightShape, double, Option<LightPlacement>> locate)
        => Picking(workspace, Manipulate(workspace.Document, lamp, label, locate));

    internal static IO<Unit> Change(Workspace workspace, LightState lamp, string key, Step<Light> change)
        => Committed(workspace.Document, key, Lights.Edit(workspace.Document, lamp.Id, change with {
            Run = light => IO.lift(Fault.Unless(light.LightStyle == lamp.Spec.Shape.Style, RhinoReason.Mismatched, lamp.Id)) >> change.Run(light),
            Holds = change.Holds.Map<Func<Light, bool>>(holds => light => light.LightStyle == lamp.Spec.Shape.Style && holds(light)),
        }));

    internal static IO<Unit> Number(Workspace workspace, LightState lamp, string key, Scale scale, double initial, Func<double, Step<Light>> change)
        => Picking(workspace, Prompt.Of(Word(LocalText.Culture, key), new ValueRequest<double>(new Domain<double>.Measured(scale)) { Default = Some(initial) },
            entered => entered.GotDefault ? unitIO : Change(workspace, lamp, key, change(entered.Value))).Ask(workspace.Document));

    internal static IO<Unit> SetColor(Workspace workspace, LightState lamp, Color initial)
        => IO.lift(() => {
            Color color = initial;
            return Rhino.UI.Dialogs.ShowColorDialog(ref color, includeButtonColors: false, dialogTitle: Word(LocalText.Culture, "Color")) ? Some(color) : None;
        }).OnMainThread.Bind(chosen => chosen.Map(color => Change(workspace, lamp, "Color",
            Step.Set(static (Light light) => light.Diffuse, static (light, diffuse) => light.Diffuse = diffuse, color))).IfNone(unitIO));

    internal static Wacton.Unicolour.Temperature Correlated(Color color) => new Unicolour(ColourSpace.Rgb255, color.R, color.G, color.B).Temperature;

    internal static Step<Light> Temperature(double kelvin)
        => Step.Write<Light>(light => IO.lift(() => {
            Wacton.Unicolour.Temperature current = Correlated(light.Diffuse);
            Wacton.Unicolour.Temperature adjusted = new(kelvin, current.IsValid ? current.Duv : 0d);
            Rgb255 emission = Lights.Peaked(new Unicolour(Configuration.Default, adjusted)).Rgb.Byte255.Clipped;
            light.Diffuse = Color.FromArgb(emission.R, emission.G, emission.B);
        }));

    internal static IO<Unit> Rename(Workspace workspace, LightState lamp)
        => Picking(workspace, Prompt.Of(Word(LocalText.Culture, "Rename"), new ValueRequest<string>(new Domain<string>.Text(new TextRules())) {
            Default = lamp.Spec.Name,
            Entry = TextEntry.Literal,
        }, entered => entered.GotDefault ? unitIO : Change(workspace, lamp, "Rename",
            Step.Set(static (Light light) => light.Name, static (light, name) => light.Name = name, entered.Value.Trim()))).Ask(workspace.Document));

    internal static IO<Unit> Duplicate(Workspace workspace, LightState lamp)
        => Picking(workspace, from plan in IO.lift(() => Move(lamp.Spec.Shape, workspace.Document.ModelAbsoluteTolerance)
                             .ToFin(Fault.Of(RhinoReason.Unavailable, lamp.Id))).OnMainThread
                              from shape in Pick(workspace.Document, "Duplicate", plan, Some(lamp.Id), Hue(lamp))
                              from copy in Commits.Commit(workspace.Document, Word(LocalText.Culture, "Duplicate"), Lights.Duplicate(workspace.Document, lamp.Id,
                                  Unchanged(lamp, shape.Written())))
                              from focused in Focus(workspace.Document, Some(copy.Value))
                              select unit);

    internal static IO<Unit> Remove(Workspace workspace, LightState lamp)
        => Committed(workspace.Document, "Remove", Lights.Remove(workspace.Document, lamp.Id)) >> Focus(workspace.Document, None);

    internal static IO<Unit> Add(Workspace workspace, LightStyle style)
        => Picking(workspace, from defaults in use(() => new Light { LightStyle = style })
                             .Bind(light => IO.lift(() => LightSpec.Of(light).Bind(found => found.ToFin(Fault.Of(RhinoReason.Unsupported, style)))))
                             .Bracket().OnMainThread
                              from source in PickPoint(workspace.Document, "PlaceSource")
                              from tolerance in IO.lift(() => workspace.Document.ModelAbsoluteTolerance).OnMainThread
                              from shape in Place(workspace.Document, defaults.Shape, source, tolerance)
                              from created in Commits.Commit(workspace.Document, Word(LocalText.Culture, "Add"), Lights.Put(workspace.Document, None,
                                  defaults with { Shape = shape, Enabled = true }))
                              from focused in Focus(workspace.Document, Some(created.Value))
                              select unit);

    internal static Color Hue(LightState lamp) => lamp.Spec.Color is Color diffuse ? diffuse : Color.White;

    private static IO<Unit> Committed<T>(RhinoDoc doc, string label, IO<T> work)
        => Commits.Commit(doc, Word(LocalText.Culture, label), work, new Redraw.AllViews()).Map(unit);

    private static Step<Light> Unchanged(LightState lamp, Step<Light> change)
        => change with {
            Run = light => IO.lift(() => LightShape.Of(light)
                .Bind(found => Fault.Unless(found == Some(lamp.Spec.Shape), RhinoReason.Mismatched, lamp.Id))) >> change.Run(light),
            Holds = None,
        };

    private static IO<Unit> Manipulate(RhinoDoc doc, LightState lamp, string label, Func<LightShape, double, Option<LightPlacement>> locate)
        => from plan in IO.lift(() => locate(lamp.Spec.Shape, doc.ModelAbsoluteTolerance).ToFin(Fault.Of(RhinoReason.Unavailable, lamp.Id))).OnMainThread
           from shape in Pick(doc, label, plan, Some(lamp.Id), Hue(lamp))
           from saved in when(shape != lamp.Spec.Shape, Committed(doc, label, Lights.Edit(doc, lamp.Id, Unchanged(lamp, shape.Written())))).As()
           select unit;

    private static IO<LightState> Selected(Workspace workspace, bool aiming)
        => Prompt.Of(Word(LocalText.Culture, aiming ? "PickAimable" : "PickLight"), new ObjectRequest(ObjectType.Light) {
            Scope = SelectionScope.None,
            PreSelect = false,
            DeselectAllBeforePostSelect = false,
            UnselectObjectsOnExit = true,
            Filter = Some<GetObjectGeometryFilter>((item, geometry, _) => item is LightObject {
                IsReference: false, IsLocked: false, Attributes.Space: ActiveSpace.ModelSpace,
            } && geometry is Light light && (!aiming || LightAim.Of(light).IsSome)),
        }, refs => from id in IO.lift(refs.Head.Map(static held => held.ObjectId).ToFin(Fault.Of(RhinoReason.Missing, nameof(LightObject))))
                   from current in Lights.Read(workspace.Document)
                   from light in IO.lift(current.Find(candidate => candidate.Id == id && candidate.Editable)
                       .ToFin(Fault.Of(RhinoReason.Unwritable, id)))
                   select light).Ask(workspace.Document);

    private static IO<T> Picking<T>(Workspace workspace, IO<T> work)
        => Workspace.PickingCamera(workspace.Document, MainLoop.Turn
            >> IO.lift(() => Fault.Unless(RhinoDoc.ActiveDoc?.RuntimeSerialNumber == workspace.Document.RuntimeSerialNumber
                && CanEdit(workspace), RhinoReason.Unavailable, workspace.Document.RuntimeSerialNumber)).OnMainThread
            >> IO.lift(() => RhinoApp.SetFocusToMainWindow(workspace.Document)).OnMainThread >> work);

    private static Option<(Line Ray, DocumentStamp Stamp, LengthUnit Unit)> Sample(Workspace workspace)
        => from frame in workspace.Picture.Frame
           from stamp in frame.Stamp
           where !workspace.Walking && InModel(workspace.Document)
           from target in frame.SurfaceAt(workspace.View.Spot)
           let camera = frame.Camera
           let fromCamera = target - camera.Pose.Frame.Origin
           let depth = -(fromCamera * camera.Pose.Frame.ZAxis)
           let near = camera.Pose.Lens is CameraLens.Parallel
               ? target + (depth - camera.Window.Near) * camera.Pose.Frame.ZAxis
               : camera.Pose.Frame.Origin + fromCamera * (camera.Window.Near / depth)
           let ray = new Line(near, target)
           where depth > 0d && ray.IsValid && Aligned(workspace.Picture.Changes, ray, workspace.Document.ModelAbsoluteTolerance)
               && camera.Unit == workspace.Document.ModelUnits
           select (ray, stamp, camera.Unit);

    private static bool Aligned(DocumentChanges changes, Line ray, double tolerance)
        => (changes.Scene & (SceneInvalidation.Clipping | SceneInvalidation.Ground)) is SceneInvalidation.None
           && !changes.Objects.Values.Any(change => change.Bounds.IsEmpty || change.Bounds.Exists(box =>
               Intersection.LineBox(ray, box, tolerance, out Interval hit)
               && hit.IsValid && hit.Min <= 1d + tolerance / ray.Length && hit.Max >= 0d));

    private static IO<Point3d> PickPoint(RhinoDoc doc, string key, PointRequest? request = null)
        => Prompt.Of(Word(LocalText.Culture, key), request ?? new(), static pick => IO.lift(Fault.Unless(
            pick.Point.IsValid && pick.View.Exists(static view => view.Space == Space.Model), RhinoReason.Invalid, pick.Point).Map(_ => pick.Point))).Ask(doc);

    private static IO<LightShape> Pick(RhinoDoc doc, string key, LightPlacement plan, Option<Guid> exclude, Color color)
        => (from preview in use(static () => new Light { IsEnabled = true })
            from point in PickPoint(doc, key, new PointRequest {
                Base = Some(plan.Origin),
                Faces = plan.SnapToSurface ? Some<Func<FaceHit, bool>>(hit => !exclude.Exists(id => hit.Object.Id == id)) : None,
                Guide = plan.Guide,
                Handlers = [plan.SnapToSurface
                    ? PointHandler.DynamicDraw((args, move) => Draw(args, move.Map(static held => held.At).IfNone(args.CurrentPoint), preview, plan, color))
                    : PointHandler.DynamicDraw(args => Draw(args, args.CurrentPoint, preview, plan, color))],
            })
            from shape in IO.lift(plan.At(point))
            select shape).Bracket().OnMainThread;

    private static IO<Unit> Draw(GetPointDrawEventArgs args, Point3d at, Light preview, LightPlacement plan, Color color)
        => Viewports.SpaceIn(Some(args.Viewport)) == Space.Model
            ? plan.At(at).ToOption().Map(shape =>
                shape.Written().Run(preview).Bind(drawn => IO.lift(() => {
                    args.Display.DrawLight(drawn, color);
                    plan.Readout(shape).Iter(note => args.Display.DrawDot(at, note));
                }))).IfNone(unitIO)
            : unitIO;

    internal static Option<LightPlacement> Move(LightShape shape, double _) => shape.Center.Map(center => new LightPlacement(center,
        at => Fault.Unless(at.IsValid, RhinoReason.Invalid, at).Map(_ => shape.Translated(at - center))) {
        Guide = new Guide { Elevator = ElevatorMode.FromPlane },
    });

    internal static Option<LightPlacement> Aim(LightShape shape, double tolerance) => shape.Aim.Map(aim => new LightPlacement(aim.Origin,
        target => shape.AimedAt(target, tolerance)) { SnapToSurface = true });

    private static IO<LightShape> Place(RhinoDoc doc, LightShape defaults, Point3d source, double tolerance)
        => defaults switch {
            LightShape.PointLight point => IO.pure<LightShape>(point with { Location = source }),
            LightShape.DirectionalLight or LightShape.SpotLight => Pick(doc, "PickTarget", new LightPlacement(source,
                target => Fault.Unless(target.DistanceTo(source) > tolerance, RhinoReason.Invalid, target)
                    .Map<LightShape>(_ => defaults is LightShape.SpotLight spot
                        ? spot with { Location = source, Direction = target - source }
                        : new LightShape.DirectionalLight(source, target - source))) { SnapToSurface = true }, None, Color.White),
            LightShape.LinearLight or LightShape.RectangularLight =>
                from end in PickPoint(doc, "PickLength", new PointRequest { Base = Some(source) })
                let along = end - source
                from valid in IO.lift(Fault.Unless(along.Length > tolerance, RhinoReason.Invalid, end))
                from shape in Pick(doc, "PickWidth", new LightPlacement(source, at => Area(defaults.Style, source, along, at, tolerance)), None, Color.White)
                select shape,
            LightShape.AmbientLight => IO.fail<LightShape>(Fault.Of(RhinoReason.Unsupported, defaults.Style)),
        };

    private static Fin<LightShape> Area(LightStyle style, Point3d source, Vector3d along, Point3d end, double tolerance) {
        Vector3d unitAxis = along / along.Length;
        Vector3d offset = end - source;
        Vector3d width = offset - offset * unitAxis * unitAxis;
        return Fault.Unless(width.IsValid && width.Length > tolerance, RhinoReason.Invalid, end).Map<LightShape>(_ => style switch {
            LightStyle.WorldLinear => new LightShape.LinearLight(source, along, width),
            _ => new LightShape.RectangularLight(source, along, width, Vector3d.CrossProduct(width, along) / (width.Length * along.Length)),
        });
    }
}
