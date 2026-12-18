using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Contents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rhino;
using Rhino.Render;

namespace Darkroom.Queue;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class QueueChecks {

    // --- [CHECKS]

    public static IO<RenderFindings> Find(QueuePlan plan, QueueJob job, QueueTarget target, QueueSettings settings, params Seq<StandardCheck> without)
        => Measured(plan, job, target, settings, without).Map(static result => result.Findings);

    internal static IO<(RenderFindings Findings, long RequiredBytes)> Measured(
        QueuePlan plan, QueueJob job, QueueTarget target, QueueSettings settings, params Seq<StandardCheck> without)
        => from found in RenderFindings.Of(plan.Checked, Some(Of(job, target, settings, 0L, without)))
           let separated = found.Found.Partition(IsMissingAsset)
           from assets in Assets(plan, job.Entries, separated.First)
           let remaining = job.Entries.Map((entry, index) => job.Continuation.Bind(progress => progress.Batch.Takes.At(index))
               .Map(take => take.SkippedAt.IsSome ? 0 : entry.Frames - take.Frames.Count).IfNone(entry.Frames)).Strict()
           let rows = (separated.Second + assets).Filter(finding => finding.Job.ForAll(index => remaining[index] > 0))
           let refused = toHashSet(rows.Filter(static finding => finding.Grade is CheckGrade.Refusal).Choose(static finding => finding.Job))
           from required in target is QueueTarget.JobFile ? IO.pure((Kept: 0L, Delivery: 0L))
               : QueuePlan.RequiredStorage(plan.Checked.Document, job, settings, refused)
           from kept in required.Kept > 0 ? KeptSpace(settings, required.Kept).Find(plan.Checked) : IO.pure(Seq<RenderFinding>())
           from delivery in required.Delivery > 0 ? RenderCheck.Space(settings.DiskReserve, required.Delivery).Find(plan.Checked) : IO.pure(Seq<RenderFinding>())
           select (new RenderFindings(rows + kept + delivery), long.CreateSaturating((Int128)required.Kept + required.Delivery));

    public static Seq<RenderCheck> Of(QueueJob job, QueueTarget target, QueueSettings settings, long requiredKeptBytes = 0L, params Seq<StandardCheck> without)
        => [
            .. RenderCheck.Standard(without: without
                + Seq(StandardCheck.Space, StandardCheck.ViewExists)
                + (target is QueueTarget.JobFile
                    ? Seq(StandardCheck.RendererInstalled, StandardCheck.RhinoIdle, StandardCheck.GpuAvailable, StandardCheck.AutoSaveOff, StandardCheck.Memory)
                    : [])),
            new RenderCheck(plan => IO.lift(() => Conversions.Present(job.Entries.IsEmpty,
                new RenderFinding(CheckGrade.Refusal, Fault.Of(DarkroomReason.NoActiveEntries, plan.Document.Name))).ToSeq()).OnMainThread),
            Viewed(job),
            Motion(job),
            .. target switch {
                QueueTarget.Here => Seq<RenderCheck>(),
                QueueTarget.JobFile { Folder: var folder } => [Linked(folder), Roomy(folder)],
                QueueTarget.OtherRhino { Folder: var folder, Quits: var quits } => [
                    Linked(folder), Roomy(folder), .. Conversions.Present(quits, Untitled).ToSeq(),
                ],
            },
            .. Conversions.Present(target is not QueueTarget.JobFile && requiredKeptBytes > 0, KeptSpace(settings, requiredKeptBytes)).ToSeq(),
        ];

    private static RenderCheck KeptSpace(QueueSettings settings, long requiredKeptBytes)
        => new(plan => KeptFrames.Folder.Bind(folder =>
            RenderCheck.Space(settings.DiskReserve, requiredKeptBytes)
                .Find(plan with { Outputs = [new FileOutput(new OutputFolder.Absolute(folder), new Stem.DocumentName())] })));

    private static RenderCheck Viewed(QueueJob job)
        => new(plan => RenderCheck.ViewExists.Find(plan).Map(found => found.Map(finding => finding with {
            Remedy = finding.Job.Bind(index => job.Entries.At(index)).Map(entry => new Remedy(
                DarkroomWords.Write(LocalText.Culture, "Check.TurnOff"),
                RenderQueue.Of(plan.Document).Write(new Commit<RenderQueue>(
                    DarkroomWords.Write(LocalText.Culture, "Undo.View.Off", ("view", entry.Label)),
                    queue => queue.Replaced(entry with { Active = false }))))),
        })));

    private static RenderCheck Motion(QueueJob job)
        => new(plan => job.Entries.Map((entry, index) => (entry, index))
            .Filter(static row => row.entry.Series.Exists(static series => series.Moves))
            .MapM(row => (from opening in row.entry.Camera(plan.Document)
                          from track in row.entry.Series.Traverse(series => row.entry.Track(plan.Document, series, opening)).As()
                          from sampled in IO.lift(track.Traverse(static at => (at.Frame(0), at.Frame(at.Count - 1))
                              .Apply(static (_, _) => unit).As()).As())
                          select Option<RenderFinding>.None)
                | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled), error => IO.pure(Some(
                    new RenderFinding(CheckGrade.Refusal, Error.New(DarkroomWords.Write("Camera.MotionProblem", ("view", row.entry.Label)), error)) {
                        Job = Some(row.index),
                        Remedy = Some(new Remedy(DarkroomWords.Write("Check.TurnOff"),
                            RenderQueue.Of(plan.Document).Write(new Commit<RenderQueue>(
                                DarkroomWords.Write("Undo.View.Off", ("view", row.entry.Label)),
                                queue => queue.Entries.Find(entry => entry.Id == row.entry.Id)
                                    .ToFin(Fault.Of(DarkroomReason.Missing, row.entry.Id))
                                    .Map(entry => queue.Replaced(entry with { Active = false })))))),
                    }))))
            .Map(static results => results.Somes()));

    // --- [ASSETS]

    private static bool IsMissingAsset(RenderFinding finding)
        => !finding.Reason.FoldM(leaf => guard<Seq>(leaf is Fault<RhinoReason> { Reason: var reason } fault
            && ((finding.Asset.IsSome && reason == Some(RhinoReason.Missing))
                || (finding.Owner.IsSome && (reason == Some(RhinoReason.Unreadable)
                    || (reason == Some(RhinoReason.Mismatched) && fault.Subject is ValueTuple<string, Option<string>>)))))).As().IsEmpty;

    private static IO<Seq<RenderFinding>> Assets(QueuePlan plan, Seq<QueuedRender> entries, Seq<RenderFinding> findings)
        => findings.IsEmpty ? IO.pure(findings) :
            from objects in Bounds(plan.Checked.Document, findings.Bind(static finding => finding.Objects).Distinct())
            from cameras in entries.Zip(plan.Batch.Takes).MapM(row =>
                Cameras(plan.Checked.Document, row.First, row.Second.Job.Camera))
            let views = cameras.Map(static (views, index) => (Views: views, Index: index)).Strict()
            from name in IO.lift(() => plan.Checked.Document.Name).OnMainThread
            select findings.Map(finding => (Finding: finding, Bounds: finding.Objects.Choose(objects.Find).Strict()))
                .Bind(asset => views.Filter(row => Visible(row.Views, asset.Bounds))
                    .Map(row => Missing(plan.Checked.Document, name, entries[row.Index], asset.Finding, row.Index)));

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
                .Traverse(camera => (entry.Size is RenderSize.Fixed fixedSize ? camera.Sized(fixedSize.Pixels) : camera)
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

    private static RenderCheck Linked(OutputFolder folder)
        => new(plan =>
            from links in Links.Closure(new LinkedModel.Opened(plan.Document.RuntimeSerialNumber))
            from model in IO.lift(() => (Textures: Conversions.Rows(plan.Document.Materials)
                .Filter(static material => !material.IsDeleted && material.RenderMaterialInstanceId == Guid.Empty)
                .Bind(static material => Conversions.Rows(material.GetTextures()))
                .Choose(static texture => {
                    using (texture) return Conversions.Present(texture.FileName);
                }).Strict(), plan.Document.LinkedInstanceDefinitionUpdate)).OnMainThread
            let left = (model.Textures + toSeq(links.Graph.Edges).Choose(static link => link.Target switch {
                LinkedModel.Stored { Path: var path } => Some(path.To()),
                LinkedModel.Opened or LinkedModel.Missing => None,
            })).Distinct()
            select left.Map(path => new RenderFinding(CheckGrade.Caution, Fault.Of(DarkroomReason.Uncopied, path)) {
                Remedy = Some(new Remedy(DarkroomWords.Write(LocalText.Culture, "Check.CopyBeside"), Copied(plan.Document, folder, path))),
            }) + Conversions.Present(
                links.Graph.EdgeCount > 0 && model.LinkedInstanceDefinitionUpdate is LinkedInstanceDefinitionUpdateStyle.Prompt,
                new RenderFinding(CheckGrade.Refusal, Fault.Of(DarkroomReason.Unattended, LinkedInstanceDefinitionUpdateStyle.Prompt)) {
                    Remedy = Some(new Remedy(DarkroomWords.Write(LocalText.Culture, "Check.AutoUpdateBlocks"),
                        IO.lift(() => ignore(plan.Document.LinkedInstanceDefinitionUpdate = LinkedInstanceDefinitionUpdateStyle.AlwaysUpdate)).OnMainThread)),
                }).ToSeq());

    private static RenderCheck Roomy(OutputFolder folder)
        => new(plan =>
            from statistics in DocumentStatistics.Read(plan.Document)
            let packing = plan with { Outputs = [new FileOutput(folder, new Stem.DocumentName())] }
            from writable in RenderCheck.OutputWritable.Find(packing)
            from space in RenderCheck.Space(0, statistics.FileLength.IfNone(0L)).Find(packing)
            select writable + space);

    private static IO<Unit> Copied(RhinoDoc doc, OutputFolder folder, string path)
        => IO.lift(() => folder.Of(Conversions.Present(doc.Path).Bind(static model => FilePath.From(model).ToOption()))).OnMainThread
            .Bind(target => IO.lift(() => File.Copy(path, Path.Join(Directory.CreateDirectory(target.To()).FullName, Path.GetFileName(path)), overwrite: false)));
}
