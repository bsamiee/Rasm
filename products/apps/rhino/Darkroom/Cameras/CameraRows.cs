using Darkroom.Queue;
using Darkroom.Queue.Planning;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Skia;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rhino;

namespace Darkroom.Cameras;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CameraRows {
    private static readonly Notation.Time s_cueTime = new(NodaTime.Duration.FromMilliseconds(1));

    private static QuantityFormat CueFormat => new(LocalText.Culture);

    internal static View Section(Workspace workspace, QueuedRender entry) {
        RhinoDoc doc = workspace.Document;
        Option<AnimationSeries> motion = entry.Series.Filter(static series => series.Moves);
        Option<CameraPlayback> preview = workspace.View.CameraPlayback.Filter(play => play.Entry == entry.Id);
        (Option<Guid> Id, RenderView View) current = (entry.SourceId, entry.View);
        Option<CameraView> lens = PlannedCameras(workspace)(entry);
        Seq<View> edits = [
            PanelLayout.Setting(Wording.Write(LocalText.Culture, "Camera.Source"), current, workspace.Queue.Sources, source =>
                workspace.Queue.Sources.Exists(available => available == source) ? Source(source.View)
                : Wording.Write(LocalText.Culture, "Camera.SourceMissing", ("name", Source(source.View))),
                source => Linked(doc, entry, source.View, source.Id)),
            .. lens.Map(camera => Framing(workspace, entry, camera)).ToSeq(),
            new View.Flex(PhysicalAxis.Horizontal, [
                Button("Camera.Freeze", from stopped in CameraNavigation.Stop(doc)
                       from camera in entry.Camera(doc)
                       from named in NamedViews.Table.Entries(doc).OnMainThread
                       from name in IO.lift(StateName.Validated(ViewRows.NextName(named, entry.Label)))
                       let source = new RenderView.Named(name)
                       from saved in Commits.Commit(doc, Wording.Write(LocalText.Culture, "Camera.Freeze"),
                           from written in NamedStates.Apply(doc, [new NamedViewState(name) { Camera = camera }])
                           from id in QueuedRender.Identify(doc, source)
                           from linked in Edited(doc, entry.Id, "Camera.Freeze", held => held with {
                               View = source,
                               SourceId = id,
                               Name = Some(held.Label),
                               Framing = held.Series.Exists(static series => series.Sequence.Kind is AnimationKind.Keyframes) ? held.Framing : None,
                               Series = held.Series.Map(static series => series with { Opening = None }),
                           })
                           select linked, echo: true)
                       select unit),
                .. entry.Framing.Map(_ => Button("Camera.ResetLens", Edited(doc, entry.Id, "Camera.ResetLens",
                    static held => held with { Framing = None }))).ToSeq(),
            ]) { Gap = Gap.Inner },
            Button(entry.Series.IsSome ? "Camera.ChangeMotion" : "Camera.AddMotion", CameraMotion.Add(workspace, Some(entry))),
            .. motion.Map(series => new View.Flex(PhysicalAxis.Vertical, [
                .. Conversions.Present(ViewportSource(entry.View), Button("Camera.Rebase", CameraNavigation.Start(doc, "Camera.Rebase",
                    from stopped in CameraNavigation.Stop(doc)
                    from opening in entry.SourceCamera(doc)
                    from changed in CameraMotion.Changed(workspace, entry, series with { Opening = Some(opening) }, Some(opening))
                    select changed))).ToSeq(),
                .. CameraMotion.Rows(workspace, entry, series),
                .. CameraNavigation.Controls(workspace, entry, series, preview),
                .. CameraMotion.TimingRows(workspace, entry, series),
                Button("Camera.RemoveMotion", Stilled(doc, entry.Id)),
            ]) { Gap = Gap.Inner }).ToSeq(),
        ];
        return PanelLayout.Section(Wording.Write(LocalText.Culture, "Camera.Title"), edits,
            motion.Map<View>(series => new View.Text(Wording.Write(LocalText.Culture, "Camera.Length",
                ("duration", CueFormat.Write(s_cueTime, series.Duration.TotalSeconds)), ("rate", series.Rate))) { Role = TypeRole.Note })) with {
            Key = new Key.Named(nameof(CameraRows)).Under(PanelInterface.KeyOf(entry.Id)),
        };
    }

    internal static string Source(RenderView source)
        => source switch {
            RenderView.Active => Wording.Write(LocalText.Culture, "Camera.Active"),
            RenderView.Specific { Viewport: var name } => Wording.Write(LocalText.Culture, "Camera.Viewport", ("name", name)),
            RenderView.Named { View: var name } => Wording.Write(LocalText.Culture, "Camera.Named", ("name", name)),
            RenderView.Snapshot { State: var name } => Wording.Write(LocalText.Culture, "Camera.Snapshot", ("name", name)),
        };

    internal static Func<QueuedRender, Option<CameraView>> PlannedCameras(Workspace workspace) {
        HashMap<Guid, CameraView> views = KeyPlanSnapshot.Held(workspace).Map(plan => toHashMap(plan.Cameras.Choose(camera =>
            camera.Entry.Map(id => (id, camera.Camera))))).IfNone([]);
        return entry => views.Find(entry.Id) || workspace.Picture.LiveCamera.Filter(_ => entry.View is RenderView.Active && entry.Opening.IsNone);
    }

    internal static string Projection(CameraView camera)
        => Wording.Write(LocalText.Culture, camera.Pose.Lens switch {
            CameraLens.Parallel => "Camera.Parallel",
            CameraLens.Perspective => "Camera.Perspective",
            CameraLens.TwoPoint => "Camera.TwoPoint",
        });

    internal static View.Layers Button(string key, IO<Unit> run) => PanelLayout.Button(Wording.Write(LocalText.Culture, key), Some(run));

    private static IO<Unit> Edited(RhinoDoc doc, Guid id, string message, Func<QueuedRender, QueuedRender> update)
        => CameraNavigation.Stop(doc) >> ViewRows.Changed(doc, id, Wording.Write(LocalText.Culture, message), held => update(held)) >> ClearedFrame(doc, id);

    internal static IO<Unit> Stilled(RhinoDoc doc, Guid id) => Edited(doc, id, "Camera.RemoveMotion", static held => held with { Series = None });

    internal static IO<Unit> ClearedFrame(RhinoDoc doc, Guid id)
        => Workspace.Write(doc, view => view.Entry == Some(id)
            ? view with { CameraFrame = None, Moment = 0, PinnedPrints = [], PinnedGrade = None } : view);

    private static IO<Unit> Linked(RhinoDoc doc, QueuedRender entry, RenderView source, Option<Guid> id)
        => from stopped in CameraNavigation.Stop(doc)
           from exists in source.Exists(doc).OnMainThread
           from available in IO.lift(Fault.Unless(exists, FinishingReason.Missing, Source(source)))
           from known in QueuedRender.Identify(doc, source)
           from matching in IO.lift(Fault.Unless(id == known, FinishingReason.Missing, Source(source)))
           let next = entry with { View = source, SourceId = id }
           from opening in ViewportSource(source) && entry.Series.Exists(static series => series.Moves)
               ? next.SourceCamera(doc).Map(Some) : IO.pure(Option<CameraView>.None)
           from linked in ViewRows.Changed(doc, entry.Id, Wording.Write(LocalText.Culture, "Camera.Link"), held =>
               Fault.Unless(held.View == entry.View && held.SourceId == entry.SourceId && held.Series == entry.Series, RhinoReason.Mismatched, entry.Label)
                   .Map(_ => held with { View = source, SourceId = id, Series = held.Series.Map(series => series with { Opening = opening }) }))
           from reset in ClearedFrame(doc, entry.Id)
           select unit;

    internal static bool ViewportSource(RenderView view) => view is RenderView.Active or RenderView.Specific;

    private static View.Flex Framing(Workspace workspace, QueuedRender entry, CameraView camera) {
        Seq<CameraMeasure> options = toSeq(Enum.GetValues<CameraMeasureAxis>())
            .Bind(axis => Seq<CameraMeasure>(new CameraMeasure.FieldOfView(axis), new CameraMeasure.Extent(axis, camera.Unit)))
            .Add(new CameraMeasure.FocalLength()).Filter(measure => measure.Fits(camera) && measure.Of(camera).IsSome).Strict();
        CameraMeasure selected = entry.Framing.Filter(held => options.Exists(option => option == held.Measure)).Map(static held => held.Measure)
            .IfNone(() => options.Head.IfNone(() => new CameraMeasure.Extent(CameraMeasureAxis.Horizontal, camera.Unit)));
        return new View.Flex(PhysicalAxis.Vertical, [
            PanelLayout.Setting(Wording.Write(LocalText.Culture, "Camera.Framing"), selected, options, measure => Wording.Write(LocalText.Culture, Word(measure)),
                measure => measure.Of(camera).Map(value => Lens(workspace.Document, entry, camera, new CameraFraming(measure, value))).IfNone(unitIO)),
            .. selected.Of(camera).Map(value => Number(entry, Word(selected), value, selected switch {
                CameraMeasure.FieldOfView => Scale.Angle.Within(double.BitIncrement(0d), double.BitDecrement(double.Pi)),
                CameraMeasure.Extent extent => new Scale(new Notation.Number { Suffix = $" {extent.Unit.DisplaySymbol}" }).Above(double.BitIncrement(0d)),
                CameraMeasure.FocalLength => new Scale(new Notation.Number { Suffix = $" {LengthUnit.Millimeters.DisplaySymbol}" }).Above(double.BitIncrement(0d)),
            }, value => Lens(workspace.Document, entry, camera, new CameraFraming(selected, value)))).ToSeq(),
        ]) { Gap = Gap.Inner };

        static string Word(CameraMeasure measure) => measure switch {
            CameraMeasure.FieldOfView { Axis: CameraMeasureAxis.Horizontal } => "Camera.HorizontalAngle",
            CameraMeasure.FieldOfView { Axis: CameraMeasureAxis.Vertical } => "Camera.VerticalAngle",
            CameraMeasure.FieldOfView => "Camera.DiagonalAngle",
            CameraMeasure.Extent { Axis: CameraMeasureAxis.Horizontal } => "Camera.HorizontalExtent",
            CameraMeasure.Extent { Axis: CameraMeasureAxis.Vertical } => "Camera.VerticalExtent",
            CameraMeasure.Extent => "Camera.DiagonalExtent",
            CameraMeasure.FocalLength => "Camera.FocalLength",
        };
    }

    internal static View Number<T>(QueuedRender entry, string key, T value, Scale scale, Func<T, IO<Unit>> write, Option<Key> location = default) where T : notnull {
        string caption = Wording.Write(LocalText.Culture, key);
        Key address = new Key.Named(key).Under(location.IfNone(() => PanelInterface.KeyOf(entry.Id)));
        Bound<T> field = new(address, caption, Some(value), edit =>
            when(edit.Phase == EditPhase.Commit || edit.Phase == EditPhase.Step, IO.lift(() => edit.Change(value)).Bind(write)).As()) {
            Settable = true, Domain = new Domain<T>.Measured(scale),
        };
        return PanelLayout.Line(caption, new Slider<T>(field) { Kind = ControlKind.Scrub });
    }

    private static IO<Unit> Lens(RhinoDoc doc, QueuedRender entry, CameraView camera, CameraFraming framing)
        => IO.lift(framing.Apply(camera)).Bind(_ => Edited(doc, entry.Id, "Camera.EditLens", held => held with { Framing = Some(framing) }));
}
