using System.ComponentModel;
using Darkroom.Grading;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Files;
using Rasm.Imaging.Skies;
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
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Panels;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Geometry.Intersect;
using Rhino.Input.Custom;

namespace Darkroom;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class SceneLighting {
    private sealed record PointEdit(string Name, Property<LightState, Point3d> Point, Func<LightState, PointRequest> Request,
        Func<RhinoDoc, LightState, LightShape, IO<Guid>> Write) {
        internal string Pick { get; init; } = "PickLight";

        internal bool Fits(LightState light) => Point.Read(light).IsSome;
    }

    private sealed record HistoryStep(string Name, Func<ValueHistory, Seq<HistoryEntry>> Left, Func<HistoryBinding, IO<ValueDiff>> Run);

    private static readonly Func<LightState, PointRequest> s_elevated = static _ => new() { Guide = new Guide { Elevator = ElevatorMode.FromPlane } };

    private static readonly PointEdit s_aim =
        new("Aim", LightProperties.Target, static light => new PointRequest().OnFaces(hit => hit.Object.Id != light.Id), Reshaped) { Pick = "PickAimable" };

    private static readonly Seq<PointEdit> s_edits = [
        new("Move", LightProperties.Position, s_elevated, Reshaped),
        s_aim,
        new("Copy", LightProperties.Position, s_elevated, static (doc, light, shape) => Lights.Duplicate(doc, light.Id, shape.Written())),
    ];

    private static readonly Seq<HistoryStep> s_steps = [
        new("Undo", static held => held.Done, static history => history.Undo),
        new("Redo", static held => held.Undone, static history => history.Redo),
    ];

    private static readonly Field<LightState, bool> s_enabled = Row.Of(LightProperties.Enabled);

    private static readonly Field<LightState, double> s_intensity = Row.Of(LightProperties.Intensity);

    private static readonly Seq<Row<LightState>> s_fields = [
        Row.Of(LightProperties.Name), Row.Of(LightProperties.Solo), Row.Of(LightProperties.Color), Row.Of(LightProperties.Temperature),
        Row.Of(LightProperties.ShadowIntensity), Stated(LightProperties.Power),
        Row.Of(LightProperties.Falloff) with { Shown = static light => light.Spec.Shape.Fades },
        Stated(LightProperties.BeamAngle), Stated(LightProperties.HotSpot), Stated(LightProperties.SpotExponent),
        Stated(LightProperties.Radius), Stated(LightProperties.Length), Stated(LightProperties.Width),
    ];

    // --- [STATE]

    internal static Option<LightState> Focused(Workspace workspace)
        => workspace.View.SceneLight.Bind(id => workspace.SceneLights.Find(light => light.Id == id));

    internal static IO<Unit> Focus(RhinoDoc doc, Option<Guid> light) => Workspace.Write(doc, view => view with { SceneLight = light });

    private static Fin<Workspace> Edited(Workspace workspace, Seq<LightState> lights) => Editable(workspace).Map(_ => workspace with { SceneLights = lights });

    private static bool CanEdit(Workspace workspace) => workspace.CanRender && !workspace.Run.Paused && InModel(workspace.Document);

    private static Fin<Unit> Editable(Workspace workspace)
        => Fault.Unless(CanEdit(workspace), RhinoReason.Unavailable, workspace.Document.RuntimeSerialNumber);

    internal static bool InModel(RhinoDoc doc)
        => Optional(doc.Views.ActiveView?.ActiveViewport).Exists(static port => Viewports.SpaceIn(Some(port)) == Space.Model);

    internal static bool HasOlderPicture(Workspace workspace)
        => workspace.Picture.Frame.IsSome && workspace.Picture.Active.IsNone && (workspace.Picture.Changes.Scene &
            (SceneInvalidation.Light | SceneInvalidation.Environment | SceneInvalidation.Sun | SceneInvalidation.Skylight)) is not SceneInvalidation.None;

    private static string Word(string key) => Wording.Write(LocalText.Culture, $"SceneLight.{key}");

    private static string Named(LightState light) => light.Spec.Name.IfNone(() => Word(light.Spec.Shape.Style.ToString()));

    // --- [VIEWPORT]

    internal static Widget Handles(WidgetState<Workspace> state)
        => (from viewport in Optional(state.Document.Views.ActiveView?.ActiveViewport)
            from facing in Conversions.Present(viewport.GetCameraFrame(out Plane view) && view.IsValid, view)
            where CanEdit(state.Value)
            select state.Value.SceneLights.Filter(static light => light.Editable).Choose(light => state.Under(PanelInterface.KeyOf(light.Id),
                    workspace => workspace.SceneLights.Find(row => row.Id == light.Id),
                    static (workspace, next) => Edited(workspace, workspace.SceneLights.Map(row => row.Id == next.Id ? next : row).Strict()))
                .Map(held => held.Grips(facing, sized: state.Value.View.SceneLight == Some(light.Id))))
                .Fold(Widget.Empty, static (all, light) => all + light)).IfNone(Widget.Empty);

    // --- [ADDITIONS]

    private sealed record Addition(string Title, Func<SetupSide, IO<Unit>> Add) {
        internal Seq<string> Terms { get; init; }
        internal bool Sided { get; init; }
    }

    private sealed record AdditionChoice(int Index, bool OtherSide);

    private static readonly Seq<(string Verb, Func<RhinoDoc, IO<Seq<Addition>>> Offered)> s_additions = [
        ("Add", static doc => IO.pure(Seq((Command: "PointLight", Style: LightStyle.WorldPoint), (Command: "Spotlight", Style: LightStyle.WorldSpot), (Command: "RectangularLight", Style: LightStyle.WorldRectangular),
                (Command: "LinearLight", Style: LightStyle.WorldLinear), (Command: "DirectionalLight", Style: LightStyle.WorldDirectional))
            .Map(row => new Addition(Word(row.Style.ToString()), _ =>
                from before in Lights.Read(doc)
                from placed in new Macro(row.Command, []).Completed(doc)
                from after in Lights.Read(doc)
                from focused in Focus(doc, after.Map(static light => light.Id).Find(id => !before.Exists(held => held.Id == id)))
                select unit)).Strict())),
        ("Setup", static doc => LightingSetups.Offered(doc).Map(setups => setups.Filter(static row => row.Setup.Lights.Map(static lights => !lights.IsEmpty).IfFail(false))
            .Map(row => new Addition(row.Title, side => IO.lift(row.On(side).Lights).Bind(lights => Rigged(doc, lights))) { Terms = row.Terms, Sided = true }).Strict())),
        ("Match", static doc => LightingSetups.Offered(doc).Map(setups => setups
            .Filter(static row => row.Setup.Cards.IsEmpty && (row.Own || row.Setup.KeepsColor is not 0f || row.Setup.KeepsFill is not 0f)).Map(row => new Addition(row.Title, _ =>
            from file in Prompt.Of(Word("Match"), new FileRequest(new FileRules(FileChoice.Open) { Kinds = [(Word("Match"), toSeq(PictureFile.Extensions))] })).Ask(doc)
            from photograph in PictureFile.Read(file.To())
            from renderer in MetalRenderer.Default
            from rig in renderer.Measured(row.Setup.Following(photograph))
            from lights in IO.lift(rig.Lights)
            from placed in Rigged(doc, lights)
            select placed) { Terms = row.Terms }).Strict())),
        ("Sky", static doc => IO.pure(s_weathers.Map(row => new Addition(Word($"Sky.{row.Name}"), _ => row.Weather.Light(doc, Word("Sky")))).Strict())),
    ];

    [Description("Weathers a model can stand in. The hour comes from its sun")]
    private static readonly Seq<(string Name, Sky Weather)> s_weathers = [
        ("Clear", Sky.Default), (nameof(Sky.Overcast), Sky.Overcast), (nameof(Sky.Fair), Sky.Fair), (nameof(Sky.Towering), Sky.Towering),
        (nameof(Sky.Thunderstorm), Sky.Thunderstorm), (nameof(Sky.Foggy), Sky.Foggy), (nameof(Sky.Dusty), Sky.Dusty),
    ];

    private static IO<(RigTarget Subject, RigBasis Facing)> Surrounded(RhinoDoc doc, string prompt)
        => from subjects in Prompt.Of(Word(prompt), new ObjectRequest(SurfaceTarget.Shapes) { Maximum = None },
               static refs => IO.lift(() => refs.Map(static held => held.ObjectId).Distinct().Strict())).Ask(doc)
           from lit in IO.lift(subjects.Head.Map(first => IterableNE.create(first, subjects.Tail.AsEnumerable())).ToFin(Fault.Of(RhinoReason.Missing, nameof(RigTarget.Subjects))))
           from viewport in Viewports.With(doc, ViewportTarget.Active, static view => IO.lift(() => view.Viewport.Id))
           select ((RigTarget)new RigTarget.Subjects(lit), (RigBasis)new RigBasis.View(viewport));

    private static IO<Unit> Rigged(RhinoDoc doc, Seq<RigLight> lights)
        => from stood in Surrounded(doc, "PickSubjects")
           from name in IO.lift(KeyName.Validated(nameof(LightRig)))
           from changes in Committed(doc, "Setup", new LightRig(name, stood.Subject, stood.Facing, Level: 1d, UnitsNet.Angle.Zero, UnitsNet.Angle.Zero, lights).Reconcile(doc))
           from focused in Focus(doc, (changes.Created + changes.Changed).Head.Map(static light => light.Id))
           select unit;

    [Description("Keeps the lights as they stand around a subject in this view, moved ones among them, as a setup of one's own")]
    private static IO<Unit> Saved(RhinoDoc doc)
        => from stood in Surrounded(doc, "PickLit")
           from lights in LightRig.Standing(doc, stood.Subject, stood.Facing)
           from shining in IO.lift(Fault.Unless(!lights.IsEmpty, RhinoReason.Missing, nameof(LightRig)))
           from gamma in Lights.PreProcessGamma(doc)
           from kept in LightingSetups.Added(doc, Word("Setup"), LightingSetup.Around(lights, gamma))
           select kept;

    // --- [EDITS]

    private static IO<Unit> Placed(RhinoDoc doc, PointEdit edit, LightState light)
        => from shape in Prompt.Of(Word(edit.Name), (edit.Request(light) with { Base = light.Spec.Shape.Center }).Previewed(pick => pick.View
                   .Bind(view => edit.Point.Written(light, pick.Point).ToOption().Map(next => next.Spec.Shape.Outline(new Plane(pick.Point, view.Direction)))).IfNone(Widget.Empty)),
               pick => IO.lift(from _ in Fault.Unless(pick.View.Exists(static view => view.Space == Space.Model), RhinoReason.Invalid, pick.Point)
                               from placed in edit.Point.Written(light, pick.Point)
                               select placed.Spec.Shape)).Ask(doc)
           from written in Committed(doc, edit.Name, edit.Write(doc, light, shape))
           from focused in Focus(doc, Some(written))
           select unit;

    private static IO<Guid> Reshaped(RhinoDoc doc, LightState light, LightShape shape)
        => Lights.EditShape(doc, light.Id, current => Fault.Unless(current == light.Spec.Shape, RhinoReason.Mismatched, light.Id).Map(_ => shape)).Map(_ => light.Id);

    private static IO<Unit> Deleted(RhinoDoc doc, LightState light) => Committed(doc, "Delete", Lights.Remove(doc, light.Id));

    private static IO<T> Committed<T>(RhinoDoc doc, string key, IO<T> work)
        => from done in Commits.Commit(doc, Word(key), Kept(doc, work), new Redraw.AllViews())
           from named in when(doc.UndoRecordingIsActive, Calls.Accepted(() => doc.SetCurrentUndoRecordDescription(Word(key)))).As()
           select done;

    // --- [HISTORY]

    [Description("The lights of a model, each with the history its document is saved with")]
    internal static StateSource<Seq<LightState>> State(RhinoDoc doc) {
        StateSource<Seq<LightState>> lights = Lights.State(doc);
        return lights with { Write = commit => Commits.Commit(doc, commit.Name, Kept(doc, lights.Write(commit)), new Redraw.AllViews()) };
    }

    private static StateSource<LightState> Alone(StateSource<Seq<LightState>> lights, Guid id)
        => StateSource.Of<LightState>(lights.Read.Map(held => held.Flatten().Filter(light => light.Id == id).Strict()), lights.Changed,
            commit => lights.Write(new Commit<Seq<LightState>>(commit.Name, held => held.TraverseM(light => light.Id == id ? commit.Change(light) : light).As())));

    private static HistoryBinding HistoryOf(RhinoDoc doc, LightState light, string key)
        => new(light.Id, Word(key), ValueBinding.Of(nameof(Light), light.Id, light, Alone(Lights.State(doc), light.Id)), IO.lift(static () => DarkroomPlugIn.Now)) {
            Document = doc, Redraw = new Redraw.AllViews(), Window = NodaTime.Duration.Zero, Capacity = 100,
        };

    [Description("Adds what the work changes in a light to its history. Rhino turns the other lights off for a light that shows alone, which is no edit of theirs")]
    private static IO<T> Kept<T>(RhinoDoc doc, IO<T> work)
        => from before in Lights.Read(doc)
           from done in work
           from after in Lights.Read(doc)
           let edited = after.Choose(light => before.Find(held => held.Id == light.Id && held != light).Map(held => (Before: held, After: light))).Strict()
           let alone = edited.Filter(static row => row.Before.Solo != row.After.Solo).Strict()
           from kept in (alone.IsEmpty ? edited : alone).IterM(row => HistoryOf(doc, row.After, "Edit").Commit(Fields(row.Before).Diff(Fields(row.After))).Map(static _ => unit))
           select done;

    private static ValueSet Fields(LightState light) => ValueSet.Fields(nameof(Light), light, target: light.Id);

    private static IO<Unit> Stepped(RhinoDoc doc, HistoryStep step, LightState light) {
        HistoryBinding history = HistoryOf(doc, light, step.Name);
        return from held in history.History
               from left in IO.lift(step.Left(held).IsEmpty ? Wording.Reason(LocalText.Culture, "SceneLight.NoStep") : Fin.Succ(unit))
               from stepped in step.Run(history)
               from focused in Focus(doc, Some(light.Id))
               select unit;
    }

    // --- [PICKS]

    private static IO<LightState> Selected(RhinoDoc doc, Option<PointEdit> edit = default)
        => from lights in Lights.Read(doc).Map(held => held.Filter(light => light.Editable && edit.ForAll(asked => asked.Fits(light))).Strict())
           from offered in IO.lift(lights.IsEmpty ? Wording.Reason(LocalText.Culture, "Command.Empty") : Fin.Succ(unit))
           from light in Prompt.Of(Word(edit.Map(static asked => asked.Pick).IfNone("PickLight")), new ObjectRequest(ObjectType.Light) {
               Scope = SelectionScope.None,
               PreSelect = false,
               DeselectAllBeforePostSelect = false,
               UnselectObjectsOnExit = true,
               Filter = Some<GetObjectGeometryFilter>((item, _, _) => lights.Exists(held => held.Id == item.Id)),
           }, refs => IO.lift(refs.Head.Bind(held => lights.Find(light => light.Id == held.ObjectId)).ToFin(Fault.Of(RhinoReason.Unwritable, nameof(LightObject)))))
               .Offering(lights.Map(held => (Named(held), new Func<RhinoDoc, IO<LightState>>(_ => IO.pure(held))))).Ask(doc)
           select light;

    private static IO<Unit> Found(RhinoDoc doc) => Selected(doc).Bind(light => Focus(doc, Some(light.Id)));

    private static IO<Unit> Picking(RhinoDoc doc, IO<Unit> work)
        => Workspace.PickingCamera(doc, Workspace.Read(doc).Bind(static workspace => IO.lift(() => Editable(workspace))).OnMainThread >> work);

    private static IO<Unit> Clicked(RhinoDoc doc, IO<Unit> work)
        => IO.lift(() => Fault.Unless(RhinoDoc.ActiveDoc?.RuntimeSerialNumber == doc.RuntimeSerialNumber, RhinoReason.Unavailable, doc.RuntimeSerialNumber)).OnMainThread
            >> FinishingPanel.Interface.Prompted(doc, Picking(doc, work));

    // --- [SAMPLES]

    internal static Command<Workspace> AimAtSample { get; } = Row.Run<Workspace>(Word("AimSample"), static workspace =>
        Clicked(workspace.Document, from sample in IO.lift(Sample(workspace).ToFin(Fault.Of(RhinoReason.Unavailable, nameof(AimAtSample))))
                                    from light in Selected(workspace.Document, s_aim)
                                    from changes in DocumentStamp.Of(workspace.Document).Map(now => DocumentChanges.Between(sample.Stamp, now))
                                    from current in IO.lift(() => Fault.Unless(Aligned(changes, sample.Ray, workspace.Document.ModelAbsoluteTolerance)
                                        && sample.Unit == workspace.Document.ModelUnits, RhinoReason.Mismatched, sample.Ray.To)).OnMainThread
                                    from aimed in Committed(workspace.Document, "Aim", Lights.AimAt(workspace.Document, light.Id, sample.Ray.To))
                                    select unit))
        with { Shown = static workspace => CanEdit(workspace) && Sample(workspace).IsSome };

    private static Option<(Line Ray, DocumentStamp Stamp, LengthUnit Unit)> Sample(Workspace workspace)
        => from frame in workspace.Picture.Frame
           from stamp in frame.Stamp
           where !workspace.Walking && InModel(workspace.Document) && frame.Camera.Unit == workspace.Document.ModelUnits
           from target in frame.SurfaceAt(workspace.View.Spot)
           from sight in frame.Camera.Project(target).Bind(at => frame.Camera.Sight(at.Normalized)).ToOption()
           let ray = new Line(sight.From, target)
           where ray.IsValid && Aligned(workspace.Picture.Changes, ray, workspace.Document.ModelAbsoluteTolerance)
           select (ray, stamp, frame.Camera.Unit);

    private static bool Aligned(DocumentChanges changes, Line ray, double tolerance)
        => (changes.Scene & (SceneInvalidation.Clipping | SceneInvalidation.Ground)) is SceneInvalidation.None
           && !changes.Objects.Values.Any(change => change.Bounds.IsEmpty || change.Bounds.Exists(box =>
               Intersection.LineBox(ray, box, tolerance, out Interval hit)
               && hit.IsValid && hit.Min <= 1d + tolerance / ray.Length && hit.Max >= 0d));

    // --- [ROWS]

    internal static Group<Workspace> Rows { get; } = new(
        Row.Each(Property.Of(static (Workspace workspace) => workspace.SceneLights, Edited))
            .Styled(arrangement: new Arrangement.List { ExpandSelection = true }) with {
            Ordered = false,
            Removable = false,
            Identity = Some<Func<LightState, Key>>(static light => PanelInterface.KeyOf(light.Id)),
            Selected = new Field<Workspace, Option<Key>>(
                Property.Of(static (Workspace workspace) => workspace.View.SceneLight, static (workspace, light) => workspace with { View = workspace.View with { SceneLight = light } })
                    .Mapped(static id => id.Map(PanelInterface.KeyOf), static key => key.Traverse(PanelInterface.IdOf).As())),
            Added = Row.Run<Workspace>(Word("Add"), static workspace => Editable(workspace).Map(_ =>
                from groups in s_additions.MapM(addition => addition.Offered(workspace.Document).Map(rows => rows.Map(row => (Section: Conversions.Present(addition.Verb is not "Add", Word(addition.Verb)), Row: row))))
                let offered = groups.Flatten().Strict()
                from asked in FinishingPanel.Interface.Ask(workspace.Document, new Question<AdditionChoice>(Word("Add"), new(0, OtherSide: false), new Group<AdditionChoice>([
                    PanelLayout.ChoiceField<AdditionChoice, int>("SceneLight.Add", static held => held.Index, static (held, index) => held with { Index = index }, toSeq(Range(0, offered.Count)),
                        index => new Item<int>(offered[index].Row.Title) { Section = offered[index].Section, Terms = offered[index].Row.Terms }),
                    Row.Of(Property.Of(static (AdditionChoice held) => held.OtherSide) with { Name = SetupSide.Caption }) with { Shown = held => offered[held.Index].Row.Sided },
                ])) { Accept = Some(Wording.Write(LocalText.Culture, "Views.Apply")) }, held => Clicked(workspace.Document, offered[held.Index].Row.Add(new(held.OtherSide))))
                select asked)),
            Face = Face,
        },
        Note("Empty", static workspace => workspace.SceneLights.IsEmpty),
        Note("ModelOnly", static workspace => !InModel(workspace.Document)),
        Row.Run<Workspace>(Word("RenderedPreview"), static workspace =>
            DisplayModes.Of(workspace.Document, ViewportTarget.Active).Write(DisplayModeDescription.RenderedId)) with {
            Shown = static workspace => {
                using DisplayModeDescription? mode = workspace.Document.Views.ActiveView?.ActiveViewport.DisplayMode;
                return CanEdit(workspace) && Focused(workspace).IsSome && (mode is null || (mode.Id != DisplayModeDescription.RaytracedId
                    && mode.DisplayAttributes.LightingScheme is not DisplayPipelineAttributes.LightingSchema.SceneLighting));
            },
        }) {
        Name = Word("Title"),
        Actions = [
            Row.Run<Workspace>(Word("Pick"), static workspace => Clicked(workspace.Document, Found(workspace.Document))) with {
                Shown = static workspace => CanEdit(workspace) && workspace.SceneLights.Exists(static light => light.Editable),
            },
            Row.Run<Workspace>(Word("Save"), static workspace => Clicked(workspace.Document, Saved(workspace.Document))) with { Shown = static workspace => CanEdit(workspace) && !workspace.SceneLights.IsEmpty },
        ],
    };

    private static Item<LightState> Face(Workspace workspace, LightState light)
        => new(Named(light)) {
            Note = Some(Word(light.Editable ? light.Spec.Shape.Style.ToString() : "ReadOnly")),
            On = Some(s_enabled),
            Value = Some<Field<LightState>>(s_intensity),
            Body = light.Editable ? [new Group<LightState>(s_fields) {
                Actions = [
                    .. s_edits.Map(edit => Row.Run<LightState>(Word(edit.Name), held => Clicked(workspace.Document, Placed(workspace.Document, edit, held))) with { Shown = edit.Fits }),
                    .. s_steps.Map(step => Row.Run<LightState>(Word(step.Name), held => Stepped(workspace.Document, step, held))),
                    Row.Run<LightState>(Word("Delete"), held => Deleted(workspace.Document, held)),
                ],
            }] : [],
        };

    private static Field<LightState, T> Stated<T>(Property<LightState, T> property) where T : notnull
        => Row.Of(property) with { Shown = light => property.Read(light).IsSome };

    private static Display<Workspace> Note(string key, Func<Workspace, bool> shown)
        => Row.Show<Workspace>(key, _ => new View.Text(Word(key)) { Role = TypeRole.Note }) with { Shown = shown };

    // --- [COMMAND]

    internal static CommandDefinition Command => new("DarkroomLight", static run => {
        RhinoDoc doc = run.Document;
        Seq<(string Verb, IO<Unit> Work)> verbs = [
            .. s_additions.Map(group => (group.Verb, group.Offered(doc).Bind(rows => rows.Exists(static row => row.Sided)
                ? LightingSetups.Sided(doc, $"SceneLight.{group.Verb}", rows, static row => row.Title).Bind(static held => held.Item.Add(held.Side))
                : GradeCommands.Chosen(doc, $"SceneLight.{group.Verb}", rows, static row => row.Title).Bind(static row => row.Add(new()))))),
            ("Save", Saved(doc)),
            .. s_edits.Map(edit => (edit.Name, Selected(doc, edit).Bind(light => Placed(doc, edit, light)))),
            ("Edit", Selected(doc).Bind(light => run.Edit(Word("Edit"), Alone(State(doc), light.Id), static _ => [], [s_enabled, s_intensity, .. s_fields]))),
            .. s_steps.Map(step => (step.Name, Selected(doc).Bind(light => Stepped(doc, step, light)))),
            ("Delete", Selected(doc).Bind(light => Deleted(doc, light))),
            ("Select", Found(doc)),
        ];
        return GradeCommands.Worked(run, "Command.Light", verbs.Map(row => (row.Verb, Picking(doc, row.Work))).Strict());
    }) { Style = Rhino.Commands.Style.ScriptRunner, Refusal = GradeCommands.Refused };
}
