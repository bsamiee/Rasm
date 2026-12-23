using System.Drawing;
using System.Globalization;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Interfaces;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Geometry.Intersect;
using Rhino.Input.Custom;
using Wacton.Unicolour;

namespace Darkroom.Interface.Lighting;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record LightPlacement(Point3d Origin, Func<Point3d, Fin<LightShape>> At) {
    public Guide Guide { get; init; } = new();
    public bool SnapToSurface { get; init; }
    public Func<LightShape, Option<string>> Readout { get; init; } = static _ => None;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SceneLighting {
    internal static Command<DarkroomState> AimAtSample { get; } = Row.Run<DarkroomState>(Word(LocalText.Culture, "AimSample"), static room =>
        Picking(room, from sample in IO.lift(Sample(room).ToFin(Fault.Of(RhinoReason.Unavailable, nameof(AimAtSample))))
                      from lamp in Selected(room, aiming: true)
                      from changes in DocumentEvents.Diff(room.Document, sample.Stamp)
                      from current in IO.lift(() => Fault.Unless(Aligned(changes, sample.Ray, room.Document.ModelAbsoluteTolerance)
                          && sample.Unit == room.Document.ModelUnits, RhinoReason.Mismatched, sample.Ray.To)).OnMainThread
                      from aimed in Committed(room.Document, "Aim", Lights.AimAt(room.Document, lamp.Id, sample.Ray.To))
                      select unit))
        with { Shown = static room => CanEdit(room) && Sample(room).IsSome };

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

    internal static Option<LightState> Focused(DarkroomState room)
        => room.View.SceneLight.Bind(id => room.SceneLights.Find(light => light.Id == id));

    internal static IO<Unit> Focus(RhinoDoc doc, Option<Guid> light)
        => DarkroomState.Write(doc, view => view with {
            SceneLight = light,
            ViewportComparison = light.IsSome ? None : view.ViewportComparison,
        });

    internal static bool CanEdit(DarkroomState room) => room.CanRender && !room.Run.Paused && InModel(room.Document);

    internal static bool InModel(RhinoDoc doc)
        => Optional(doc.Views.ActiveView?.ActiveViewport).Exists(static port => Viewports.SpaceIn(Some(port)) == Space.Model);

    internal static bool ShowsLighting(RhinoDoc doc) {
        using DisplayModeDescription? mode = doc.Views.ActiveView?.ActiveViewport.DisplayMode;
        return mode is not null && (mode.Id == DisplayModeDescription.RaytracedId
            || mode.DisplayAttributes.LightingScheme is DisplayPipelineAttributes.LightingSchema.SceneLighting);
    }

    internal static IO<Unit> Preview(DarkroomState room)
        => Viewports.With(room.Document, new ViewportTarget.Active(), view =>
            Commits.Drawn(room.Document, new Redraw.View(view.View), DisplayModes.Select(view.Viewport, DisplayModeDescription.RenderedId)));

    internal static bool HasOlderPicture(DarkroomState room)
        => room.Picture.Frame.IsSome && room.Picture.Active.IsNone && (room.Picture.Changes.Scene &
            (SceneInvalidation.Light | SceneInvalidation.Environment | SceneInvalidation.Sun | SceneInvalidation.Skylight)) is not SceneInvalidation.None;

    internal static string Word(CultureInfo culture, string key) => DarkroomWords.Write(culture, $"SceneLight.{key}");

    internal static IO<Unit> Find(DarkroomState room)
        => Picking(room, Selected(room, aiming: false).Bind(lamp => Focus(room.Document, Some(lamp.Id))));

    internal static IO<Unit> Edit(DarkroomState room, LightState lamp, string label,
        Func<LightShape, double, Option<LightPlacement>> locate)
        => Picking(room, Manipulate(room.Document, lamp, label, locate));

    internal static IO<Unit> Change(DarkroomState room, LightState lamp, string key, Step<Light> change)
        => Committed(room.Document, key, Lights.Edit(room.Document, lamp.Id, change with {
            Run = light => IO.lift(Fault.Unless(light.LightStyle == lamp.Spec.Shape.Style, RhinoReason.Mismatched, lamp.Id)) >> change.Run(light),
            Holds = change.Holds.Map<Func<Light, bool>>(holds => light => light.LightStyle == lamp.Spec.Shape.Style && holds(light)),
        }));

    internal static IO<Unit> Number(DarkroomState room, LightState lamp, string key, Scale scale, double initial, Func<double, Step<Light>> change)
        => Picking(room, Prompt.Of(Word(LocalText.Culture, key), new ValueRequest<double>(new Domain<double>.Measured(scale)) { Default = Some(initial) },
            entered => entered.GotDefault ? unitIO : Change(room, lamp, key, change(entered.Value))).Ask(room.Document));

    internal static IO<Unit> SetColor(DarkroomState room, LightState lamp, Color initial)
        => IO.lift(() => {
            Color color = initial;
            return Rhino.UI.Dialogs.ShowColorDialog(ref color, includeButtonColors: false, dialogTitle: Word(LocalText.Culture, "Color")) ? Some(color) : None;
        }).OnMainThread.Bind(chosen => chosen.Map(color => Change(room, lamp, "Color",
            Step.Set(static (Light light) => light.Diffuse, static (light, diffuse) => light.Diffuse = diffuse, color))).IfNone(unitIO));

    internal static Wacton.Unicolour.Temperature Correlated(Color color) => new Unicolour(ColourSpace.Rgb255, color.R, color.G, color.B).Temperature;

    internal static Step<Light> Temperature(double kelvin)
        => Step.Write<Light>(light => IO.lift(() => {
            Wacton.Unicolour.Temperature current = Correlated(light.Diffuse);
            Wacton.Unicolour.Temperature adjusted = new(kelvin, current.IsValid ? current.Duv : 0d);
            Rgb255 emission = Lights.Peaked(new Unicolour(Configuration.Default, adjusted)).Rgb.Byte255.Clipped;
            light.Diffuse = System.Drawing.Color.FromArgb(emission.R, emission.G, emission.B);
        }));

    internal static IO<Unit> Rename(DarkroomState room, LightState lamp)
        => Picking(room, Prompt.Of(Word(LocalText.Culture, "Rename"), new ValueRequest<string>(new Domain<string>.Text(new TextRules())) {
            Default = lamp.Spec.Name,
            Entry = TextEntry.Literal,
        }, entered => entered.GotDefault ? unitIO : Change(room, lamp, "Rename",
            Step.Set(static (Light light) => light.Name, static (light, name) => light.Name = name, entered.Value.Trim()))).Ask(room.Document));

    internal static IO<Unit> Duplicate(DarkroomState room, LightState lamp)
        => Picking(room, from plan in IO.lift(() => Move(lamp.Spec.Shape, room.Document.ModelAbsoluteTolerance)
                             .ToFin(Fault.Of(RhinoReason.Unavailable, lamp.Id))).OnMainThread
                         from shape in Pick(room.Document, "Duplicate", plan, Some(lamp.Id), Hue(lamp))
                         from copy in Commits.Commit(room.Document, Word(LocalText.Culture, "Duplicate"), Lights.Duplicate(room.Document, lamp.Id,
                             Unchanged(lamp, shape.Written())))
                         from focused in Focus(room.Document, Some(copy.Value))
                         select unit);

    internal static IO<Unit> Remove(DarkroomState room, LightState lamp)
        => Committed(room.Document, "Remove", Lights.Remove(room.Document, lamp.Id)) >> Focus(room.Document, None);

    internal static IO<Unit> Add(DarkroomState room, LightStyle style)
        => Picking(room, from defaults in use(() => new Light { LightStyle = style })
                             .Bind(light => IO.lift(() => LightSpec.Of(light).Bind(found => found.ToFin(Fault.Of(RhinoReason.Unsupported, style)))))
                             .Bracket().OnMainThread
                         from source in PickPoint(room.Document, "PlaceSource")
                         from tolerance in IO.lift(() => room.Document.ModelAbsoluteTolerance).OnMainThread
                         from shape in Place(room.Document, defaults.Shape, source, tolerance)
                         from created in Commits.Commit(room.Document, Word(LocalText.Culture, "Add"), Lights.Put(room.Document, None,
                             defaults with { Shape = shape, Enabled = true }))
                         from focused in Focus(room.Document, Some(created.Value))
                         select unit);

    internal static Color Hue(LightState lamp) => lamp.Spec.Color is Color diffuse ? diffuse : System.Drawing.Color.White;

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

    private static IO<LightState> Selected(DarkroomState room, bool aiming)
        => Prompt.Of(Word(LocalText.Culture, aiming ? "PickAimable" : "PickLight"), new ObjectRequest(ObjectType.Light) {
            Scope = SelectionScope.None,
            PreSelect = false,
            DeselectAllBeforePostSelect = false,
            UnselectObjectsOnExit = true,
            Filter = Some<GetObjectGeometryFilter>((item, geometry, _) => item is LightObject {
                IsReference: false, IsLocked: false, Attributes.Space: ActiveSpace.ModelSpace,
            } && geometry is Light light && (!aiming || LightAim.Of(light).IsSome)),
        }, refs => from id in IO.lift(refs.Head.Map(static held => held.ObjectId).ToFin(Fault.Of(RhinoReason.Missing, nameof(LightObject))))
                   from current in Lights.Read(room.Document)
                   from light in IO.lift(current.Find(candidate => candidate.Id == id && candidate.Editable)
                       .ToFin(Fault.Of(RhinoReason.Unwritable, id)))
                   select light).Ask(room.Document);

    private static IO<T> Picking<T>(DarkroomState room, IO<T> work)
        => DarkroomState.PickingCamera(room.Document, MainLoop.Turn
            >> IO.lift(() => Fault.Unless(RhinoDoc.ActiveDoc?.RuntimeSerialNumber == room.Document.RuntimeSerialNumber
                && CanEdit(room), RhinoReason.Unavailable, room.Document.RuntimeSerialNumber)).OnMainThread
            >> IO.lift(() => RhinoApp.SetFocusToMainWindow(room.Document)).OnMainThread >> work);

    private static Option<(Line Ray, DocumentStamp Stamp, LengthUnit Unit)> Sample(DarkroomState room)
        => from frame in room.Picture.Frame
           from stamp in frame.Stamp
           where !room.Walking && InModel(room.Document)
           from target in frame.SurfaceAt(room.View.Spot)
           let camera = frame.Camera
           let fromCamera = target - camera.Pose.Frame.Origin
           let depth = -(fromCamera * camera.Pose.Frame.ZAxis)
           let near = camera.Pose.Lens is CameraLens.Parallel
               ? target + (depth - camera.Window.Near) * camera.Pose.Frame.ZAxis
               : camera.Pose.Frame.Origin + fromCamera * (camera.Window.Near / depth)
           let ray = new Line(near, target)
           where depth > 0d && ray.IsValid && Aligned(room.Picture.Changes, ray, room.Document.ModelAbsoluteTolerance)
               && camera.Unit == room.Document.ModelUnits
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
                        : new LightShape.DirectionalLight(source, target - source))) { SnapToSurface = true }, None, System.Drawing.Color.White),
            LightShape.LinearLight or LightShape.RectangularLight =>
                from end in PickPoint(doc, "PickLength", new PointRequest { Base = Some(source) })
                let along = end - source
                from valid in IO.lift(Fault.Unless(along.Length > tolerance, RhinoReason.Invalid, end))
                from shape in Pick(doc, "PickWidth", new LightPlacement(source, at => Area(defaults.Style, source, along, at, tolerance)), None, System.Drawing.Color.White)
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
