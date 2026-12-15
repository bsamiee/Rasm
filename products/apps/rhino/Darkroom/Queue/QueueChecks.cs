using Rasm.Data.Files;
using Rasm.Data.Records;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Contents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.UI;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rhino;
using Rhino.DocObjects;

namespace Darkroom.Queue;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class QueueChecks {
    private static readonly Seq<RenderCheck> s_hosted = [RenderCheck.ViewExists, RenderCheck.RendererInstalled, RenderCheck.RhinoIdle, RenderCheck.GpuAvailable, RenderCheck.AutoSaveOff];

    // --- [SETS]

    public static Seq<RenderCheck> Of(QueueJob job, QueueTarget target, QueueSettings settings)
        => target switch {
            QueueTarget.Here => [.. Standard(settings), Empty(job), Leased(settings), Viewed(job)],
            QueueTarget.JobFile { Folder: var folder } => [
                .. RenderCheck.Standard(settings.DiskReserve, double.PositiveInfinity).Filter(static check => !s_hosted.Exists(hosted => hosted == check)),
                Empty(job), Viewed(job), Linked(folder), Roomy(folder),
            ],
            QueueTarget.OtherRhino { Folder: var folder, Quits: var quits } => [
                .. Standard(settings), Empty(job), Leased(settings), Viewed(job), .. Conversions.Present(quits, Untitled).ToSeq(), Linked(folder), Roomy(folder),
            ],
        };

    internal static IO<Unit> Saved
        => IO.lift(static () => Conversions.Rows(RhinoDoc.OpenDocuments()).Filter(static open => open.Modified && Conversions.Present(open.Path).IsSome).Strict())
            .Bind(static open => open.MapM(static doc => Exchange.Write(doc, new WriteTarget.Save())))
            .Map(static _ => unit)
            .OnMainThread;

    private static Seq<RenderCheck> Standard(QueueSettings settings) => RenderCheck.Standard(settings.DiskReserve).Filter(static check => check != RenderCheck.ViewExists);

    // --- [ROWS]

    private static RenderCheck Empty(QueueJob job)
        => new(plan => IO.pure(Conversions.Present(job.Entries.IsEmpty, Refused(DarkroomReason.NoActiveEntries, plan.Document.Name)).ToSeq()));

    private static RenderCheck Leased(QueueSettings settings)
        => new(_ => QueueRun.Live(settings).Map(live => live.Map(item => Refused(DarkroomReason.Running, item.Owner.Map(static owner => owner.ProcessId)) with {
            Remedy = Some(new Remedy(LocalText.Of("Stop that run").Local, QueueRun.Release(settings, item.Id, new ReleaseAction.Cancel()))),
        })));

    private static RenderCheck Viewed(QueueJob job)
        => new(plan => RenderCheck.ViewExists.Find(plan).Map(found => found.Map(finding => finding with {
            Remedy = finding.Job.Bind(index => job.Entries.At(index)).Map(entry => new Remedy(
                LocalText.Of("Turn the entry off").Local,
                RenderQueue.Of(plan.Document).Write(new Commit<RenderQueue>(LocalText.Of("Turn off {0}", entry.Label).Local, queue => queue.Replaced(entry with { Active = false }))))),
        })));

    private static RenderCheck Untitled { get; } = new(static _ => IO.lift(static () => Conversions.Rows(RhinoDoc.OpenDocuments())
        .Filter(static open => open.Modified && Conversions.Present(open.Path).IsNone)
        .Map(static open => Refused(DarkroomReason.Edited, open.RuntimeSerialNumber) with { Remedy = Some(new Remedy(LocalText.Of("Save titled documents").Local, Saved)) })
        .Strict()));

    private static RenderCheck Linked(OutputFolder folder)
        => new(plan =>
            from links in Links.Closure(new LinkedModel.Opened(plan.Document.RuntimeSerialNumber))
            from textures in IO.lift(() => Conversions.Rows(plan.Document.Materials)
                .Filter(static material => !material.IsDeleted && Conversions.Present(material.RenderMaterialInstanceId).IsNone)
                .Bind(static material => Conversions.Rows(material.GetTextures()))
                .Choose(static texture => Conversions.Present(texture.FileName))
                .Strict())
            let left = (textures + toSeq(links.Graph.Edges).Choose(static link => link.Target switch {
                LinkedModel.Stored { Path: var path } => Some(path),
                LinkedModel.Opened => None,
            })).Distinct()
            select left.Map(path => new RenderFinding(CheckGrade.Caution, Fault.Of(DarkroomReason.Uncopied, path)) {
                Remedy = Some(new Remedy(LocalText.Of("Copy beside the job").Local, Copied(plan.Document, folder, path))),
            })
                + Conversions.Present(
                    links.Graph.EdgeCount > 0 && plan.Document.LinkedInstanceDefinitionUpdate is LinkedInstanceDefinitionUpdateStyle.Prompt,
                    Refused(DarkroomReason.Unattended, LinkedInstanceDefinitionUpdateStyle.Prompt) with {
                        Remedy = Some(new Remedy(LocalText.Of("Update linked blocks without asking").Local,
                            IO.lift(() => ignore(plan.Document.LinkedInstanceDefinitionUpdate = LinkedInstanceDefinitionUpdateStyle.AlwaysUpdate)))),
                    }).ToSeq());

    private static RenderCheck Roomy(OutputFolder folder)
        => new(plan => Placed(plan.Document, folder).Match(
            Succ: target =>
                from statistics in DocumentStatistics.Read(plan.Document)
                from room in IO.lift(() => toSeq(LanguageExt.List.unfold(Some(new DirectoryInfo(target.To())), static current => current.Map(static held => (held, Optional(held.Parent)))))
                    .Find(static parent => parent.Exists)
                    .Map(static existing => new DriveInfo(existing.FullName).AvailableFreeSpace))
                select (from size in statistics.FileLength from free in room where free < size select Refused(DarkroomReason.Space, (target, free, size))).ToSeq(),
            Fail: static error => IO.pure(Seq(new RenderFinding(CheckGrade.Refusal, error)))));

    // --- [REMEDIES]

    private static IO<Unit> Copied(RhinoDoc doc, OutputFolder folder, string path)
        => IO.lift(() => Placed(doc, folder))
            .Bind(target => IO.lift(() => File.Copy(path, Path.Join(Directory.CreateDirectory(target.To()).FullName, Path.GetFileName(path)), overwrite: false)));

    private static Fin<FolderPath> Placed(RhinoDoc doc, OutputFolder folder) => folder.Of(Conversions.Present(doc.Path).Bind(static path => FilePath.From(path).ToOption()));

    private static RenderFinding Refused(DarkroomReason reason, object? subject) => new(CheckGrade.Refusal, Fault.Of(reason, subject));
}
