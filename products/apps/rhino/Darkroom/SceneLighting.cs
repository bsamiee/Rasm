using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Files;
using Rasm.Metal;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Lighting;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Styling;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Geometry.Intersect;
using Rhino.Input.Custom;

namespace Darkroom;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SceneLighting {

    // --- [STATE]

    internal static Option<LightState> Focused(Workspace workspace)
        => workspace.View.SceneLight.Bind(id => workspace.SceneLights.Find(light => light.Id == id));

    internal static WorkspaceView Focusing(WorkspaceView view, Option<Guid> light)
        => view with { SceneLight = light, ViewportComparison = light.IsSome ? None : view.ViewportComparison };

    internal static IO<Unit> Focus(RhinoDoc doc, Option<Guid> light) => Workspace.Write(doc, view => Focusing(view, light));

    internal static Fin<Workspace> Edited(Workspace workspace, Seq<LightState> lights)
        => Editable(workspace).Map(_ => workspace with { SceneLights = lights });

    internal static bool CanEdit(Workspace workspace) => workspace.CanRender && !workspace.Run.Paused && InModel(workspace.Document);

    internal static Fin<Unit> Editable(Workspace workspace)
        => Fault.Unless(CanEdit(workspace), RhinoReason.Unavailable, workspace.Document.RuntimeSerialNumber);

    internal static bool InModel(RhinoDoc doc)
        => Optional(doc.Views.ActiveView?.ActiveViewport).Exists(static port => Viewports.SpaceIn(Some(port)) == Space.Model);

    internal static bool ShowsLighting(RhinoDoc doc) {
        using DisplayModeDescription? mode = doc.Views.ActiveView?.ActiveViewport.DisplayMode;
        return mode is not null && (mode.Id == DisplayModeDescription.RaytracedId
            || mode.DisplayAttributes.LightingScheme is DisplayPipelineAttributes.LightingSchema.SceneLighting);
    }

    internal static bool HasOlderPicture(Workspace workspace)
        => workspace.Picture.Frame.IsSome && workspace.Picture.Active.IsNone && (workspace.Picture.Changes.Scene &
            (SceneInvalidation.Light | SceneInvalidation.Environment | SceneInvalidation.Sun | SceneInvalidation.Skylight)) is not SceneInvalidation.None;

    internal static string Word(CultureInfo culture, string key) => Wording.Write(culture, $"SceneLight.{key}");

    // --- [VIEWPORT]

    internal static IO<Unit> Preview(Workspace workspace)
        => Viewports.With(workspace.Document, new ViewportTarget.Active(), view =>
            Commits.Drawn(workspace.Document, new Redraw.View(view.View), DisplayModes.Select(view.Viewport, DisplayModeDescription.RenderedId)));

    internal static Widget Handles(WidgetState<Workspace> state)
        => (from light in Focused(state.Value)
            from viewport in Optional(state.Document.Views.ActiveView?.ActiveViewport)
            from facing in Conversions.Present(viewport.GetCameraFrame(out Plane view) && view.IsValid, view)
            where light.Editable && CanEdit(state.Value)
            from held in state.Under(PanelInterface.KeyOf(light.Id), workspace => workspace.SceneLights.Find(row => row.Id == light.Id),
                static (workspace, next) => Edited(workspace, workspace.SceneLights.Map(row => row.Id == next.Id ? next : row).Strict()))
            select held.Grips(facing)).IfNone(Widget.Empty);

    // --- [EDITS]

    internal static Seq<(string Name, Option<string> Section, IO<Unit> Add)> Additions(Workspace workspace) {
        string likePicture = Word(LocalText.Culture, "LikePicture");
        return [
            .. Seq((Command: "PointLight", Style: LightStyle.WorldPoint), (Command: "Spotlight", Style: LightStyle.WorldSpot), (Command: "RectangularLight", Style: LightStyle.WorldRectangular),
                    (Command: "LinearLight", Style: LightStyle.WorldLinear), (Command: "DirectionalLight", Style: LightStyle.WorldDirectional))
                .Map(row => (Word(LocalText.Culture, row.Style.ToString()), Option<string>.None, Drawn(workspace, row.Command))),
            .. (StudioRig.Presets + StudioDay.Presets.Map(static day => day.Map(static value => value.Rig)))
                .Choose(rig => rig.Value.Lights.ToOption().Map(lights => (rig.Title, Some(Word(LocalText.Culture, "Rig")), Rigged(workspace, lights)))),
            .. RigMatch.Presets.Map(match => (match.Title, Some(likePicture),
                from file in StockDialog.File(likePicture, new FileRules(FileChoice.Open) { Kinds = [(likePicture, toSeq(ImageFile.Extensions))] }, workspace.Document)
                from photograph in ImageFile.Read(file.To())
                from renderer in MetalRenderer.Default
                from rig in renderer.Measured(match.Value.Arranged(photograph))
                from lights in IO.lift(rig.Lights)
                from placed in Rigged(workspace, lights)
                select placed)),
        ];
    }

    private static IO<Unit> Rigged(Workspace workspace, Seq<RigLight> lights)
        => Picking(workspace, from subjects in Prompt.Of(Word(LocalText.Culture, "PickSubjects"), new ObjectRequest(SurfaceTarget.Shapes) { End = new SelectionEnd.OnEnter() },
                                  static refs => IO.lift(() => refs.Map(static held => held.ObjectId).Distinct().Strict())).Ask(workspace.Document)
                              from lit in IO.lift(subjects.Head.Map(first => IterableNE.create(first, subjects.Tail.AsEnumerable())).ToFin(Fault.Of(RhinoReason.Missing, nameof(RigTarget.Subjects))))
                              from viewport in Viewports.With(workspace.Document, new ViewportTarget.Active(), static view => IO.lift(() => view.Viewport.Id))
                              from name in IO.lift(KeyName.Validated(nameof(LightRig)))
                              from changes in Commits.Commit(workspace.Document, Word(LocalText.Culture, "Rig"),
                                  new LightRig(name, new RigTarget.Subjects(lit), new RigBasis.View(viewport), Level: 1d, UnitsNet.Angle.Zero, UnitsNet.Angle.Zero, lights).Reconcile(workspace.Document),
                                  new Redraw.AllViews())
                              from focused in Focus(workspace.Document, (changes.Created + changes.Changed).Head.Map(static light => light.Id))
                              select unit);

    private static IO<Unit> Drawn(Workspace workspace, string command)
        => Picking(workspace, from placed in new Macro(command, []).Completed(workspace.Document)
                              from lights in Lights.Read(workspace.Document)
                              from focused in Focus(workspace.Document,
                                  lights.Map(static light => light.Id).Find(id => !workspace.SceneLights.Exists(held => held.Id == id)))
                              select unit);

    internal static IO<Unit> Find(Workspace workspace)
        => Picking(workspace, Selected(workspace, aiming: false).Bind(light => Focus(workspace.Document, Some(light.Id))));

    internal static IO<Unit> Move(Workspace workspace, LightState light)
        => Picking(workspace, Placed(workspace, light, "Move").Bind(shape => Reshaped(workspace, light, "Move", shape)));

    internal static IO<Unit> Aim(Workspace workspace, LightState light)
        => Picking(workspace, Pointed(workspace, light, "Aim", LightProperties.Target, new PointRequest().OnFaces(hit => hit.Object.Id != light.Id)).Bind(shape => Reshaped(workspace, light, "Aim", shape)));

    internal static IO<Unit> Duplicate(Workspace workspace, LightState light)
        => Picking(workspace, from shape in Placed(workspace, light, "Duplicate")
                              from copy in Commits.Commit(workspace.Document, Word(LocalText.Culture, "Duplicate"),
                                  Lights.Duplicate(workspace.Document, light.Id, shape.Written()))
                              from focused in Focus(workspace.Document, Some(copy))
                              select unit);

    internal static Command<Workspace> AimAtSample { get; } = Row.Run<Workspace>(Word(LocalText.Culture, "AimSample"), static workspace =>
        Picking(workspace, from sample in IO.lift(Sample(workspace).ToFin(Fault.Of(RhinoReason.Unavailable, nameof(AimAtSample))))
                           from light in Selected(workspace, aiming: true)
                           from changes in sample.Stamp.ChangesIn(workspace.Document)
                           from current in IO.lift(() => Fault.Unless(Aligned(changes, sample.Ray, workspace.Document.ModelAbsoluteTolerance)
                               && sample.Unit == workspace.Document.ModelUnits, RhinoReason.Mismatched, sample.Ray.To)).OnMainThread
                           from aimed in Committed(workspace.Document, "Aim", Lights.AimAt(workspace.Document, light.Id, sample.Ray.To))
                           select unit))
        with { Shown = static workspace => CanEdit(workspace) && Sample(workspace).IsSome };

    private static IO<Unit> Reshaped(Workspace workspace, LightState light, string key, LightShape shape)
        => Committed(workspace.Document, key, Lights.EditShape(workspace.Document, light.Id, current =>
            Fault.Unless(current == light.Spec.Shape, RhinoReason.Mismatched, light.Id).Map(_ => shape)));

    private static IO<Unit> Committed<T>(RhinoDoc doc, string key, IO<T> work)
        => Commits.Commit(doc, Word(LocalText.Culture, key), work, new Redraw.AllViews()).Map(unit);

    // --- [PICKS]

    private static IO<LightShape> Placed(Workspace workspace, LightState light, string key)
        => Pointed(workspace, light, key, LightProperties.Position, new PointRequest { Guide = new Guide { Elevator = ElevatorMode.FromPlane } });

    private static IO<LightShape> Pointed(Workspace workspace, LightState light, string key, Property<LightState, Point3d> point, PointRequest request)
        => Prompt.Of(Word(LocalText.Culture, key), (request with { Base = light.Spec.Shape.Center }).Previewed(move =>
                point.Written(light, move.At).Map(next => next.Spec.Shape.Outline(new Plane(move.At, move.View.Direction))).IfFail(Widget.Empty)),
            pick => IO.lift(from _ in Fault.Unless(pick.View.Exists(static view => view.Space == Space.Model), RhinoReason.Invalid, pick.Point)
                            from placed in point.Written(light, pick.Point)
                            select placed.Spec.Shape)).Ask(workspace.Document);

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
            >> IO.lift(() => Fault.Unless(RhinoDoc.ActiveDoc?.RuntimeSerialNumber == workspace.Document.RuntimeSerialNumber,
                RhinoReason.Unavailable, workspace.Document.RuntimeSerialNumber).Bind(_ => Editable(workspace))).OnMainThread
            >> IO.lift(() => RhinoApp.SetFocusToMainWindow(workspace.Document)).OnMainThread >> work);

    // --- [SAMPLES]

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
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class SceneLightRows {
    private static readonly Field<Workspace, Option<Key>> s_focused = new(
        Property.Of(static (Workspace workspace) => workspace.View.SceneLight,
                static (workspace, light) => workspace with { View = SceneLighting.Focusing(workspace.View, light) })
            .Mapped(static id => id.Map(PanelInterface.KeyOf), static key => key.Traverse(PanelInterface.IdOf).As()));

    private static readonly Seq<Row<LightState>> s_fields = [
        Row.Of(LightProperties.Name), Row.Of(LightProperties.Solo), Row.Of(LightProperties.Color), Row.Of(LightProperties.Temperature),
        Row.Of(LightProperties.ShadowIntensity), Stated(LightProperties.Power),
        Row.Of(LightProperties.Falloff) with { Shown = static light => light.Spec.Shape.Fades },
        Stated(LightProperties.BeamAngle), Stated(LightProperties.HotSpot), Stated(LightProperties.SpotExponent),
        Stated(LightProperties.Radius), Stated(LightProperties.Length), Stated(LightProperties.Width),
    ];

    internal static Rasm.Editing.Fields.Group<Workspace> Lights { get; } = new(
        Row.Each(Property.Of(static (Workspace workspace) => workspace.SceneLights, SceneLighting.Edited))
            .Styled(arrangement: new Arrangement.List { ExpandSelection = true }) with {
            Ordered = false,
            Identity = Some<Func<LightState, Key>>(static light => PanelInterface.KeyOf(light.Id)),
            Selected = s_focused,
            Added = Row.Run<Workspace>(Word("Add"), static workspace => SceneLighting.Editable(workspace).Map(_ => SceneLighting.Additions(workspace)).Map(additions =>
                FinishingPanel.Interface.Ask(workspace.Document, PanelLayout.Choices("SceneLight.Add", 0, toSeq(Range(0, additions.Count)),
                    index => new Item<int>(additions[index].Name) { Section = additions[index].Section }), index => additions[index].Add))),
            Face = Face,
        },
        Note("Empty", static workspace => workspace.SceneLights.IsEmpty),
        Note("ModelOnly", static workspace => !SceneLighting.InModel(workspace.Document)),
        Row.Run<Workspace>(Word("RenderedPreview"), static workspace => SceneLighting.Preview(workspace)) with {
            Shown = static workspace => SceneLighting.CanEdit(workspace) && SceneLighting.Focused(workspace).IsSome && !SceneLighting.ShowsLighting(workspace.Document),
        }) {
        Name = Word("Title"),
        Actions = [Row.Run<Workspace>(Word("Pick"), static workspace => SceneLighting.Find(workspace)) with {
            Shown = static workspace => SceneLighting.CanEdit(workspace) && workspace.SceneLights.Exists(static light => light.Editable),
        }],
    };

    private static Item<LightState> Face(Workspace workspace, LightState light) {
        string kind = Word(light.Spec.Shape.Style.ToString());
        return new(light.Spec.Name.IfNone(kind)) {
            Note = Some(light.Editable ? kind : Word("ReadOnly")),
            On = Some(Row.Of(LightProperties.Enabled)),
            Value = Some<Field<LightState>>(Row.Of(LightProperties.Intensity)),
            Body = light.Editable ? [new Rasm.Editing.Fields.Group<LightState>(s_fields) {
                Actions = [
                    Row.Run<LightState>(Word("Move"), held => SceneLighting.Move(workspace, held)) with { Shown = static held => held.Spec.Shape.Center.IsSome },
                    Row.Run<LightState>(Word("Aim"), held => SceneLighting.Aim(workspace, held)) with { Shown = static held => held.Spec.Shape.Aim.IsSome },
                    Row.Run<LightState>(Word("Duplicate"), held => SceneLighting.Duplicate(workspace, held)) with { Shown = static held => held.Spec.Shape.Center.IsSome },
                ],
            }] : [],
        };
    }

    private static Field<LightState, T> Stated<T>(Property<LightState, T> property) where T : notnull
        => Row.Of(property) with { Shown = light => property.Read(light).IsSome };

    private static Display<Workspace> Note(string key, Func<Workspace, bool> shown)
        => Row.Show<Workspace>(key, _ => new View.Text(Word(key)) { Role = TypeRole.Note }) with { Shown = shown };

    private static string Word(string key) => SceneLighting.Word(LocalText.Culture, key);
}
