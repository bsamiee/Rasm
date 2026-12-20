using Darkroom.Queue.Frames;
using Darkroom.Queue.Runs;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Contents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Viewport;
using Rasm.Skia.Editing;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino.Render;
using Rhino;

namespace Darkroom.Queue.Planning;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class QueueChecks {

    // --- [CHECKS]

    private static readonly Seq<StandardCheck> s_perView = [StandardCheck.ViewExists, StandardCheck.OverscanPossible, StandardCheck.SizeValid, StandardCheck.Memory];
    private static readonly Seq<StandardCheck> s_renderer = [StandardCheck.RendererInstalled, StandardCheck.RhinoIdle, StandardCheck.GpuAvailable];

    public static IO<RenderFindings> Find(QueuePlan plan, QueueJob job, QueueTarget target, QueueSettings settings, params Seq<StandardCheck> without)
        => Measured(plan, job, target, settings, without).Map(static result => result.Findings);

    internal static IO<(RenderFindings Findings, long RequiredBytes)> Measured(
        QueuePlan plan, QueueJob job, QueueTarget target, QueueSettings settings, params Seq<StandardCheck> without)
        => from found in RenderFindings.Of(plan.Checked with { Jobs = [] }, Some(Global(job, target, without))).OnMainThread
           from renderer in target is QueueTarget.JobFile ? IO.pure(new RenderFindings([])) : RenderFindings.Of(
               plan.Checked with { Jobs = plan.Checked.Jobs.Take(1) }, Some(Standard(s_renderer, settings, without))).OnMainThread
           let separated = found.Found.Partition(IsMissingAsset)
           from viewed in plan.Entries.MapM(row => Viewed(plan.Checked.Document, row, target, settings, without))
           let rows = plan.Refusals + viewed.Flatten() + renderer.Found.Map(static finding => finding with { Job = None }) + separated.Second
           let passing = plan.Without(Refused(rows))
           from assets in Assets(passing, separated.First)
           from paths in Paths(passing.Without(Refused(assets)), job)
           from required in target is QueueTarget.JobFile ? IO.pure((Kept: 0L, Delivery: 0L, Refusals: Seq<RenderFinding>()))
               : passing.Without(Refused(assets + paths)).RequiredStorage(job, settings)
           from kept in required.Kept > 0 ? KeptSpace(settings, required.Kept).Find(plan.Checked).OnMainThread : IO.pure(Seq<RenderFinding>())
           from delivery in required.Delivery > 0 ? StandardCheck.Space.Check(settings.DiskReserve, required: required.Delivery).Find(plan.Checked).OnMainThread : IO.pure(Seq<RenderFinding>())
           select (new RenderFindings(rows + assets + paths + required.Refusals + kept + delivery), long.CreateSaturating((Int128)required.Kept + required.Delivery));

    internal static HashSet<int> Refused(Seq<RenderFinding> findings)
        => toHashSet(findings.Filter(static finding => finding.Grade is CheckGrade.Refusal).Choose(static finding => finding.Job));

    internal static RenderFindings Global(RenderFindings findings) => new(findings.Found.Filter(static finding => finding.Job.IsNone));

    internal static HashMap<int, string> Reasons(RenderFindings findings)
        => toHashMap(findings.Found.Filter(static finding => finding.Grade is CheckGrade.Refusal)
            .Choose(finding => finding.Job.Map(index => (Index: index, finding.Reason.Message)))
            .GroupBy(static row => row.Index, static row => row.Message)
            .Select(static group => (group.Key, string.Join(Environment.NewLine, group.Distinct()))));

    internal static IO<RenderFindings> Preflight(RhinoDoc doc, RenderQueue queue)
        => from settings in DarkroomSettings.Stored.Read.Map(static settings => settings.Queue)
           from job in QueueJob.Of(doc, queue)
           from plan in QueuePlan.Inspect(doc, job, settings)
           from found in Find(plan, job, queue.Target, settings)
           select found;

    internal static RenderFinding Refusal(RhinoDoc doc, QueuedRender entry, int index, Error error)
        => new(CheckGrade.Refusal, error) {
            Job = Some(index), Remedy = Some(TurnOff(doc, entry)),
        };

    private static Seq<RenderCheck> Global(QueueJob job, QueueTarget target, Seq<StandardCheck> without)
        => [
            .. RenderCheck.Standard(without: without + s_perView + s_renderer + Seq(StandardCheck.Space)
                + Conversions.Present(target is QueueTarget.JobFile, StandardCheck.AutoSaveOff).ToSeq()),
            new RenderCheck(plan => IO.lift(() => Conversions.Present(job.Entries.IsEmpty,
                new RenderFinding(CheckGrade.Refusal, Fault.Of(DarkroomReason.NoActiveEntries, plan.Document.Name))).ToSeq()).OnMainThread),
            .. target switch {
                QueueTarget.Here => Seq(Linked(None)),
                QueueTarget.JobFile { Folder: var folder } => [Linked(Some(folder)), Roomy(folder)],
                QueueTarget.OtherRhino { Folder: var folder, Quits: var quits } => [
                    Linked(Some(folder)), Roomy(folder), .. Conversions.Present(quits, Untitled).ToSeq(),
                ],
            },
        ];

    private static RenderCheck KeptSpace(QueueSettings settings, long requiredKeptBytes)
        => new(plan => KeptFrames.Folder.Bind(folder =>
            StandardCheck.Space.Check(settings.DiskReserve, required: requiredKeptBytes)
                .Find(plan with { Outputs = [new FileOutput(new OutputFolder.Absolute(folder), new Stem.DocumentName())] })));

    private static IO<Seq<RenderFinding>> Viewed(RhinoDoc doc, QueuePlan.PlannedTake row, QueueTarget target, QueueSettings settings,
        Seq<StandardCheck> without)
        => QueuePlan.Capture(from findings in RenderFindings.Of(new RenderPlan(doc, [row.Take.Job], []),
                   Some(Standard(s_perView, settings, target is QueueTarget.JobFile ? without.Add(StandardCheck.Memory) : without))).OnMainThread
                             from motion in when(!findings.Found.Exists(static finding => finding.Grade is CheckGrade.Refusal), Motion(doc, row.Entry, row.Take.Job.Camera)).As()
                             select findings.Found.Map(finding => finding with { Job = Some(row.Index), Remedy = finding.Remedy || Some(TurnOff(doc, row.Entry)) }))
            .Map(result => result.Match(Right: identity,
                Left: error => Seq(Refusal(doc, row.Entry, row.Index, error))));

    private static Seq<RenderCheck> Standard(Seq<StandardCheck> included, QueueSettings settings, Seq<StandardCheck> excluded)
        => included.Filter(check => !excluded.Contains(check)).Map(check => check.Check(settings.DiskReserve));

    private static Remedy TurnOff(RhinoDoc doc, QueuedRender entry)
        => new(DarkroomWords.Write(LocalText.Culture, "Check.TurnOff"),
            RenderQueue.Of(doc).Write(new Commit<RenderQueue>(DarkroomWords.Write(LocalText.Culture, "Undo.View.Off", ("view", entry.Label)),
                queue => queue.Entries.Find(held => held.Id == entry.Id).ToFin(Fault.Of(DarkroomReason.Missing, entry.Id))
                    .Map(held => queue.Replaced(held with { Active = false })))));

    private static IO<Unit> Motion(RhinoDoc doc, QueuedRender entry, Option<CameraView> camera)
        => entry.Series.Filter(static series => series.Moves).Traverse(series =>
            from opening in camera.Match(Some: IO.pure, None: () => entry.Camera(doc))
            from track in entry.Track(doc, series, opening)
            from sampled in IO.lift((track.Frame(0), track.Frame(track.Count - 1)).Apply(static (_, _) => unit).As())
            select unit).As().Map(unit);

    private static IO<Seq<RenderFinding>> Paths(QueuePlan plan, QueueJob job)
        => !job.DeliverOnComplete || !job.Output.Overwrite || plan.Formats.IsEmpty ? IO.pure(Seq<RenderFinding>()) :
           from placed in plan.Entries.Choose(static row => row.Take.Output.Map(output => (Row: row, Output: output)))
               .MapM(row => QueuePlan.Capture(from place in IO.lift((row.Output.Folder.Of(job.Origin || job.Model), row.Output.Stem.Of(job.Origin || job.Model))
                       .Apply(static (folder, stem) => (Folder: folder, Stem: stem)).As())
                                              from number in IO.lift(row.Row.Entry.Series.Traverse(_ => SequenceNumber.From(row.Row.Entry.Frames - 1)).As())
                                              let positions = number.Map(static last => Seq(Some(SequenceNumber.MinValue), Some(last)).Distinct()).IfNone(Seq(Option<SequenceNumber>.None))
                                              let names = plan.NamesFor(row.Output, positions)
                                              from files in OutputName.Plan(place.Folder, place.Stem, names, row.Output.Convention, row.Output.Mode)
                                              select files.Map(static file => file.Path)).Map(result => (row.Row, Result: result)))
           let refused = placed.Choose(row => row.Result.Match(Right: static _ => Option<RenderFinding>.None,
               Left: error => Some(Refusal(plan.Checked.Document, row.Row.Entry, row.Row.Index, error))))
           let files = placed.Bind(row => row.Result.ToOption().IfNone([]).Map(path => (row.Row, Path: path.To())))
           select refused + toSeq(files.GroupBy(static row => row.Path, static row => row.Row, StringComparer.OrdinalIgnoreCase)
               .Where(static collision => collision.Skip(1).Any())
               .SelectMany(collision => collision.Select(row => Refusal(plan.Checked.Document, row.Entry, row.Index, Fault.Of(RhinoReason.Taken, collision.Key)))));

    // --- [ASSETS]

    private static bool IsMissingAsset(RenderFinding finding)
        => !finding.Reason.FoldM(leaf => guard<Seq>(leaf is Fault<RhinoReason> { Reason: var reason } fault
            && ((finding.Asset.IsSome && reason == Some(RhinoReason.Missing))
                || (finding.Owner.IsSome && (reason == Some(RhinoReason.Unreadable)
                    || (reason == Some(RhinoReason.Mismatched) && fault.Subject is ValueTuple<string, Option<string>>)))))).As().IsEmpty;

    private static IO<Seq<RenderFinding>> Assets(QueuePlan plan, Seq<RenderFinding> findings)
        => findings.IsEmpty || plan.Entries.IsEmpty ? IO.pure(Seq<RenderFinding>()) :
            from objects in Bounds(plan.Checked.Document, findings.Bind(static finding => finding.Objects).Distinct())
            from views in plan.Entries.MapM(row => Cameras(plan.Checked.Document, row.Entry, row.Take.Job.Camera).Map(cameras => (Row: row, Cameras: cameras)))
            from name in IO.lift(() => plan.Checked.Document.Name).OnMainThread
            select findings.Map(finding => (Finding: finding, Bounds: finding.Objects.Choose(objects.Find).Strict()))
                .Bind(asset => views.Filter(row => Visible(row.Cameras, asset.Bounds))
                    .Map(row => Missing(plan.Checked.Document, name, row.Row.Entry, asset.Finding, row.Row.Index)));

    public static IO<Seq<Guid>> AffectedViews(RhinoDoc doc, Seq<QueuedRender> entries, Seq<Guid> objects)
        => from bounds in Bounds(doc, objects)
           let boxes = toSeq(bounds.Values).Strict()
           from visible in entries.MapM(entry =>
               from cameras in Cameras(doc, entry)
               select Conversions.Present(Visible(cameras, boxes), entry.Id))
           select visible.Somes();

    private static IO<Seq<CameraView>> Cameras(RhinoDoc doc, QueuedRender entry, Option<CameraView> opening = default)
        => (from moments in entry.Moments(doc, opening)
            from cameras in moments.IsEmpty || moments.Exists(static moment => moment.Camera.IsNone)
                ? opening.Match(Some: IO.pure, None: () => entry.Camera(doc)).Map(static camera => Seq(camera))
                : IO.pure(Seq<CameraView>())
            from sized in IO.lift((cameras + moments.Choose(static moment => moment.Camera)).Distinct()
                .Traverse(camera => entry.OutputCamera(camera)
                    .Bind(sized => entry.Overscan > 0d ? sized.Overscanned(entry.Overscan).Map(static frame => frame.Padded) : sized)).As())
            select sized)
            | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled), static _ => IO.pure(Seq<CameraView>()));

    private static IO<HashMap<Guid, BoundingBox>> Bounds(RhinoDoc doc, Seq<Guid> objects)
        => IO.lift(() => toHashMap(objects.Choose(id => Optional(doc.Objects.FindId(id)?.Geometry)
            .Map(static geometry => geometry.GetBoundingBox(accurate: false))
            .Filter(static box => box.IsValid).Map(box => (id, box))))).OnMainThread;

    private static bool Visible(Seq<CameraView> cameras, Seq<BoundingBox> boxes) => cameras.IsEmpty || boxes.IsEmpty || cameras.Exists(camera => RenderRegion.Around(camera, boxes, 0, 1).IsSome);

    private static RenderFinding Missing(RhinoDoc doc, string name, QueuedRender entry, RenderFinding finding, int index) {
        string path = (finding.Asset || finding.Owner).IfNone(finding.Reason.Message);
        string file = Path.GetFileName(path.Replace('\\', '/'));
        return finding with {
            Job = Some(index),
            Asset = Some(path),
            Grade = CheckGrade.Refusal,
            Reason = Error.New(DarkroomWords.Write(LocalText.Culture, "Notice.View.Missing",
                ("view", entry.Label), ("file", file), ("owner", finding.Owner.IfNone(name))), finding.Reason),
            Remedy = finding.Remedy.Map(remedy => remedy with { Run = remedy.Run >> Relinked(doc, path, file) }),
        };
    }

    private static IO<Unit> Relinked(RhinoDoc doc, string path, string file)
        => (from folder in IO.lift(() => (Conversions.Present(Utilities.FindFile(doc, path)) || Conversions.Present(Utilities.FindFile(doc, file)))
                 .Bind(static found => FilePath.From(found).ToOption()).Map(static found => found.Folder))
            from shown in folder.Traverse(placed => new Notice.Toast(doc, new ViewportSet.One(new ViewportTarget.Active()),
                DarkroomWords.Write(LocalText.Culture, "Check.Relinked", ("file", file), ("folder", placed.To()))).Show()).As()
            select unit).OnMainThread;

    // --- [HANDOFF]

    internal static IO<Unit> Saved
        => IO.lift(static () => Conversions.Rows(RhinoDoc.OpenDocuments()).Filter(static open => open.Modified && Conversions.Present(open.Path).IsSome).Strict())
            .Bind(static open => open.MapM(static doc => Exchange.Write(doc, new WriteTarget.Save())))
            .Map(static _ => unit)
            .OnMainThread;

    private static RenderCheck Untitled { get; } = new(static _ => IO.lift(static () => Conversions.Rows(RhinoDoc.OpenDocuments())
        .Filter(static open => open.Modified && Conversions.Present(open.Path).IsNone)
        .Map(static open => new RenderFinding(CheckGrade.Refusal, Fault.Of(DarkroomReason.Edited, open.RuntimeSerialNumber)) {
            Remedy = Some(new Remedy(DarkroomWords.Write(LocalText.Culture, "Check.SaveTitled"), Saved)),
        }).Strict()).OnMainThread);

    private static RenderCheck Linked(Option<OutputFolder> folder)
        => new(plan =>
            from links in Links.Closure(new LinkedModel.Opened(plan.Document.RuntimeSerialNumber))
            from model in IO.lift(() => (Textures: folder.IsNone ? Seq<string>() : Conversions.Rows(plan.Document.Materials)
                .Filter(static material => !material.IsDeleted && material.RenderMaterialInstanceId == Guid.Empty)
                .Bind(static material => Conversions.Rows(material.GetTextures()))
                .Choose(static texture => {
                    using (texture) return Conversions.Present(texture.FileName);
                }).Strict(), plan.Document.LinkedInstanceDefinitionUpdate)).OnMainThread
            let left = (model.Textures + toSeq(links.Graph.Edges).Choose(static link => link.Target switch {
                LinkedModel.Stored { Path: var path } => Some(path.To()),
                LinkedModel.Opened or LinkedModel.Missing => None,
            })).Distinct()
            select folder.ToSeq().Bind(destination => left.Map(path => new RenderFinding(CheckGrade.Caution, Fault.Of(DarkroomReason.Uncopied, path)) {
                Remedy = Some(new Remedy(DarkroomWords.Write(LocalText.Culture, "Check.CopyBeside"), Copied(plan.Document, destination, path))),
            })) + Conversions.Present(
                links.Graph.EdgeCount > 0 && model.LinkedInstanceDefinitionUpdate is LinkedInstanceDefinitionUpdateStyle.Prompt,
                new RenderFinding(CheckGrade.Refusal, Fault.Of(DarkroomReason.Unattended, LinkedInstanceDefinitionUpdateStyle.Prompt)) {
                    Remedy = Some(new Remedy(DarkroomWords.Write(LocalText.Culture, "Check.AutoUpdateBlocks"),
                        IO.lift(() => ignore(plan.Document.LinkedInstanceDefinitionUpdate = LinkedInstanceDefinitionUpdateStyle.AlwaysUpdate)).OnMainThread)),
                }).ToSeq());

    private static RenderCheck Roomy(OutputFolder folder)
        => new(plan =>
            from statistics in DocumentStatistics.Read(plan.Document)
            let packing = plan with { Outputs = [new FileOutput(folder, new Stem.DocumentName())] }
            from writable in StandardCheck.OutputWritable.Check().Find(packing)
            from space in StandardCheck.Space.Check(0, required: statistics.FileLength.IfNone(0L)).Find(packing)
            select writable + space);

    private static IO<Unit> Copied(RhinoDoc doc, OutputFolder folder, string path)
        => from target in IO.lift(() => folder.Of(Conversions.Present(doc.Path).Bind(static model => FilePath.From(model).ToOption()))).OnMainThread
           from file in IO.lift(FilePath.From(Path.Join(target.To(), Path.GetFileName(path))))
           from copied in FilePublication.Write(file, written =>
               use(() => new FileStream(path, new FileStreamOptions { Mode = FileMode.Open, Access = FileAccess.Read, Options = FileOptions.Asynchronous }))
                   .Bind(input => IO.liftAsync(env => input.CopyToAsync(written, env.Token).ToUnit())).Bracket(), FileWriteMode.CreateNew)
           select copied;
}
