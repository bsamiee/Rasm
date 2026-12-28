using System.Runtime.CompilerServices;
using Darkroom.Grading;
using Darkroom.Looks;
using Darkroom.Queue.Runs;
using Rasm.Editing;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Skia.Sessions;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;

namespace Darkroom.Queue.Planning;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class QueueChecks {
    private static readonly Seq<RenderCheck> s_perView = [RenderCheck.ViewExists, RenderCheck.OverscanPossible, RenderCheck.SizeValid, RenderCheck.Memory, RenderCheck.SurroundingsFound];
    private static readonly Seq<RenderCheck> s_renderer = [RenderCheck.RendererInstalled, RenderCheck.RhinoIdle, RenderCheck.GpuAvailable];

    // --- [FINDINGS]

    public static IO<RenderFindings> Find(QueuePlan plan, ViewSet set, QueueTarget target, QueueSettings settings, params Seq<RenderCheck> without)
        => Measured(plan, set, target, settings, without).Map(static result => result.Findings);

    internal static IO<(RenderFindings Findings, long RequiredBytes)> Measured(
        QueuePlan plan, ViewSet set, QueueTarget target, QueueSettings settings, params Seq<RenderCheck> without)
        => from found in RenderFindings.Of(plan.Checked, Some(Global(set, target, without))).OnMainThread
           from renderer in target is QueueTarget.JobFile ? IO.pure(new RenderFindings([])) : RenderFindings.Of(
               plan.Checked with { Jobs = plan.Checked.Jobs.Take(1) }, Some(Except(s_renderer, without))).OnMainThread
           from viewed in plan.Entries.MapM(row => Viewed(plan, row, target, without))
           let shared = found.Found.Map(finding => finding with { Jobs = finding.Jobs.Map(at => plan.Entries[at].Index).Strict() })
           let separated = (viewed.Flatten() + shared).Partition(IsMissingAsset)
           let rows = plan.Refusals + separated.Second + renderer.Found.Map(static finding => finding with { Jobs = [] })
           let passing = plan.Without(Refused(rows))
           from assets in Assets(passing, separated.First)
           from paths in Paths(passing.Without(Refused(assets)), set)
           from required in target is QueueTarget.JobFile ? IO.pure((Kept: 0L, Delivery: 0L, Refusals: Seq<RenderFinding>()))
               : passing.Without(Refused(assets + paths)).RequiredStorage(set, settings)
           from kept in required.Kept > 0 ? KeptSpace(settings, required.Kept).Find(plan.Checked).OnMainThread : IO.pure(Seq<RenderFinding>())
           from delivery in required.Delivery > 0 ? RenderCheck.Space.Find(plan.Checked with { Reserve = settings.FreeSpace, Required = required.Delivery }).OnMainThread : IO.pure(Seq<RenderFinding>())
           select (new RenderFindings(rows + assets + paths + required.Refusals + kept + delivery), long.CreateSaturating((Int128)required.Kept + required.Delivery));

    internal static HashSet<int> Refused(Seq<RenderFinding> findings)
        => toHashSet(findings.Filter(static finding => finding.Grade is CheckGrade.Refusal).Bind(static finding => finding.Jobs));

    internal static RenderFindings Global(RenderFindings findings) => new(findings.Found.Filter(static finding => finding.Jobs.IsEmpty));

    internal static IO<RenderFindings> Preflight(RhinoDoc doc, ViewList queue)
        => from settings in QueueSettings.Read
           from set in ViewSet.Of(doc, queue)
           from plan in QueuePlan.Inspect(doc, set, settings)
           from found in Find(plan, set, queue.Target, settings)
           select found;

    internal static RenderFinding Refusal(RhinoDoc doc, QueuedRender entry, int index, Error error)
        => new(CheckGrade.Refusal, error) {
            Jobs = [index], Remedy = Some(TurnOff(doc, entry)),
        };

    private static Seq<RenderCheck> Global(ViewSet set, QueueTarget target, Seq<RenderCheck> without)
        => [
            .. Except(RenderCheck.Standard, without + s_perView + s_renderer + Seq(RenderCheck.Space)
                + Conversions.Present(target is QueueTarget.JobFile, RenderCheck.AutoSaveOff).ToSeq()),
            new RenderCheck(plan => IO.lift(() => Conversions.Present(set.Entries.IsEmpty,
                new RenderFinding(CheckGrade.Refusal, Fault.Of(FinishingReason.NoActiveEntries, plan.Document.Name))).ToSeq()).OnMainThread),
            .. target switch {
                QueueTarget.Here => Seq(Linked(None)),
                QueueTarget.JobFile { Folder: var folder } => [Linked(Some(folder)), Roomy(folder)],
                QueueTarget.OtherRhino { Quits: var quits } => [Linked(None), .. Conversions.Present(quits, Untitled).ToSeq()],
            },
        ];

    private static RenderCheck KeptSpace(QueueSettings settings, long requiredKeptBytes)
        => new(plan => KeptFrames.Folder.Bind(folder =>
            RenderCheck.Space.Find(plan with {
                Outputs = [new FileOutput(new OutputFolder.Absolute(folder), new Stem.DocumentName())],
                Reserve = settings.FreeSpace,
                Required = requiredKeptBytes,
            })));

    private static IO<Seq<RenderFinding>> Viewed(QueuePlan plan, QueuePlan.PlannedView row, QueueTarget target, Seq<RenderCheck> without) {
        RhinoDoc doc = plan.Checked.Document;
        Seq<RenderFinding> Refused(Error error) => [Refusal(doc, row.Entry, row.Index, error)];
        return from findings in QueuePlan.Recover(RenderFindings.Of(new RenderPlan(doc, [row.Job.Job], []),
                       Some(Except(s_perView, target is QueueTarget.JobFile ? without.Add(RenderCheck.Memory) : without))).OnMainThread
                   .Map(found => found.Found.Map(finding => finding with { Jobs = [row.Index], Remedy = finding.Remedy || Some(TurnOff(doc, row.Entry)) })), Refused)
               from drawn in QueuePlan.Recover(
                   from size in plan.Extent(row)
                   from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
                   from run in GradeEffect.Definition.Run(Some(doc), row.Grade)
                   from drawable in run.Drawable(extent)
                   select Seq<RenderFinding>(), Refused)
               from read in row.Grade.Needs.Shot && row.Entry.Series.IsSome ? QueuePlan.Recover(Unrendered(row), Refused) : IO.pure(Seq<RenderFinding>())
               select findings + drawn + read;
    }

    private static IO<Seq<RenderFinding>> Unrendered(QueuePlan.PlannedView row)
        => KeptFrames.Index(row.Entry.Id).Map(kept => {
            Seq<int> planned = row.Job.Frames.Choose(static moment => moment.Number).Map(static number => number.To()).Strict();
            HashSet<int> held = toHashSet(planned + kept.Map(static print => print.Moment.To()));
            Seq<int> absent = toSeq(Range(0, planned.Max(0))).Filter(number => !held.Contains(number)).Strict();
            return (absent.Head, absent.Last).Apply((first, last) => new RenderFinding(
                CheckGrade.Caution, Fault.Of(FinishingReason.Unrendered, (row.Entry.Label, first + 1, last + 1))) { Jobs = [row.Index] }).As().ToSeq();
        });

    private static Seq<RenderCheck> Except(Seq<RenderCheck> checks, Seq<RenderCheck> without) => checks.Filter(check => !without.Exists(held => held == check));

    private static Remedy TurnOff(RhinoDoc doc, QueuedRender entry)
        => new(Wording.Write(LocalText.Culture, "Check.TurnOff"),
            ViewList.Of(doc).Write(new Commit<ViewList>(Wording.Write(LocalText.Culture, "Undo.View.Off", ("view", entry.Label)),
                queue => queue.Entries.Find(held => held.Id == entry.Id).ToFin(Fault.Of(FinishingReason.Missing, entry.Id))
                    .Map(held => queue.Replaced(held with { Active = false })))));

    private static IO<Seq<RenderFinding>> Paths(QueuePlan plan, ViewSet set)
        => !set.Delivers || !set.Output.Overwrite || plan.Formats.IsEmpty ? IO.pure(Seq<RenderFinding>()) :
           from placed in plan.Entries.Choose(static row => row.Job.Output.Map(output => (Row: row, Output: output)))
               .MapM(row => QueuePlan.Capture(from place in IO.lift((row.Output.Folder.Of(set.Document), row.Output.Stem.Of(set.Document))
                       .Apply(static (folder, stem) => (Folder: folder, Stem: stem)).As())
                                              from number in IO.lift(row.Row.Entry.Series.Traverse(_ => SequenceNumber.From(row.Row.Entry.Frames - 1)).As())
                                              let positions = number.Map(static last => Seq(Some(SequenceNumber.MinValue), Some(last)).Distinct()).IfNone(Seq(Option<SequenceNumber>.None))
                                              let names = plan.NamesFor(row.Output, positions)
                                              from files in OutputName.Plan(place.Folder, place.Stem, names, row.Output.Convention, row.Output.Mode)
                                              select files.Map(static file => file.Path),
                   error => Refusal(plan.Checked.Document, row.Row.Entry, row.Row.Index, error)).Map(result => (row.Row, Result: result)))
           let refused = placed.Choose(static row => row.Result.Match(Left: Some, Right: static _ => Option<RenderFinding>.None))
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
            from views in plan.Entries.MapM(row => Cameras(plan.Checked.Document, row.Entry, row.Job.Frames, row.Job.Job.Camera).Map(cameras => (Row: row, Cameras: cameras)))
            from name in IO.lift(() => plan.Checked.Document.Name).OnMainThread
            select findings.Map(finding => (Finding: finding, Bounds: finding.Objects.Choose(objects.Find).Strict()))
                .Bind(asset => views.Filter(row => (asset.Finding.Jobs.IsEmpty || asset.Finding.Jobs.Exists(index => index == row.Row.Index)) && Visible(row.Cameras, asset.Bounds))
                    .Map(row => Missing(plan.Checked.Document, name, row.Row.Entry, asset.Finding, row.Row.Index)));

    public static IO<Seq<Guid>> AffectedViews(RhinoDoc doc, Seq<QueuedRender> entries, Seq<Guid> objects)
        => from bounds in Bounds(doc, objects)
           let boxes = toSeq(bounds.Values).Strict()
           from visible in entries.MapM(entry =>
               from cameras in Cameras(doc, entry)
               select Conversions.Present(Visible(cameras, boxes), entry.Id))
           select visible.Somes();

    private static IO<Seq<CameraView>> Cameras(RhinoDoc doc, QueuedRender entry)
        => entry.Moments(doc).Bind(moments => Cameras(doc, entry, moments, None))
            | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled), static _ => IO.pure(Seq<CameraView>()));

    private static IO<Seq<CameraView>> Cameras(RhinoDoc doc, QueuedRender entry, Seq<JobFrame> moments, Option<CameraView> opening)
        => (moments.IsEmpty || moments.Exists(static moment => moment.Camera.IsNone)
                ? opening.Match(Some: IO.pure, None: () => entry.Camera(doc)).Map(static camera => Seq(camera))
                : IO.pure(Seq<CameraView>())).Bind(cameras => IO.lift((cameras + moments.Choose(static moment => moment.Camera)).Distinct()
                    .Traverse(camera => entry.OutputCamera(camera)
                        .Bind(sized => entry.Overscan > 0d ? sized.Overscanned(entry.Overscan).Map(static frame => frame.Padded) : sized)).As()))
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
            Jobs = [index],
            Asset = Some(path),
            Grade = CheckGrade.Refusal,
            Reason = Error.New(Wording.Write(LocalText.Culture, "Notice.View.Missing",
                ("view", entry.Label), ("file", file), ("owner", finding.Owner.IfNone(name))), finding.Reason),
            Remedy = finding.Remedy.Map(remedy => remedy with { Run = remedy.Run >> Relinked(doc, path, file) }),
        };
    }

    private static IO<Unit> Relinked(RhinoDoc doc, string path, string file)
        => (from folder in IO.lift(() => (Conversions.Present(Utilities.FindFile(doc, path)) || Conversions.Present(Utilities.FindFile(doc, file)))
                 .Bind(static found => FilePath.From(found).ToOption()).Map(static found => found.Folder))
            from shown in folder.Traverse(placed => Notice.Toast(doc,
                Wording.Write(LocalText.Culture, "Check.Relinked", ("file", file), ("folder", placed.To())))).As()
            select unit).OnMainThread;

    // --- [HANDOFF]

    internal static IO<Unit> Saved
        => IO.lift(static () => Conversions.Rows(RhinoDoc.OpenDocuments()).Filter(static open => open.Modified && Conversions.Present(open.Path).IsSome).Strict())
            .Bind(static open => open.MapM(static doc => doc.Write([new DocumentFile()])))
            .Map(static _ => unit)
            .OnMainThread;

    private static RenderCheck Untitled { get; } = new(static _ => IO.lift(static () => Conversions.Rows(RhinoDoc.OpenDocuments())
        .Filter(static open => open.Modified && Conversions.Present(open.Path).IsNone)
        .Map(static open => new RenderFinding(CheckGrade.Refusal, Fault.Of(FinishingReason.Edited, open.RuntimeSerialNumber)) {
            Remedy = Some(new Remedy(Wording.Write(LocalText.Culture, "Check.SaveTitled"), Saved)),
        }).Strict()).OnMainThread);

    private static RenderCheck Linked(Option<OutputFolder> folder)
        => new(plan =>
            from links in plan.Linked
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
            select folder.ToSeq().Bind(destination => left.Map(path => new RenderFinding(CheckGrade.Caution, Fault.Of(FinishingReason.Uncopied, path)) {
                Remedy = Some(new Remedy(Wording.Write(LocalText.Culture, "Check.CopyBeside"), Copied(plan.Document, destination, path))),
            })) + Conversions.Present(
                links.Graph.EdgeCount > 0 && model.LinkedInstanceDefinitionUpdate is LinkedInstanceDefinitionUpdateStyle.Prompt,
                new RenderFinding(CheckGrade.Refusal, Fault.Of(FinishingReason.Unattended, LinkedInstanceDefinitionUpdateStyle.Prompt)) {
                    Remedy = Some(new Remedy(Wording.Write(LocalText.Culture, "Check.AutoUpdateBlocks"),
                        IO.lift(() => ignore(plan.Document.LinkedInstanceDefinitionUpdate = LinkedInstanceDefinitionUpdateStyle.AlwaysUpdate)).OnMainThread)),
                }).ToSeq());

    private static RenderCheck Roomy(OutputFolder folder)
        => new(plan =>
            from file in DocumentFileMetrics.Read(plan.Document)
            let packing = plan with { Outputs = [new FileOutput(folder, new Stem.DocumentName())], Reserve = 0L, Required = file.FileLength.IfNone(0L) }
            from writable in RenderCheck.OutputWritable.Find(packing)
            from space in RenderCheck.Space.Find(packing)
            select writable + space);

    private static IO<Unit> Copied(RhinoDoc doc, OutputFolder folder, string path)
        => from target in IO.lift(() => folder.Of(Conversions.Present(doc.Path).Bind(static model => FilePath.From(model).ToOption()))).OnMainThread
           from file in IO.lift(FilePath.From(Path.Join(target.To(), Path.GetFileName(path))))
           from copied in FilePublication.Write(file, written =>
               use(() => new FileStream(path, new FileStreamOptions { Mode = FileMode.Open, Access = FileAccess.Read, Options = FileOptions.Asynchronous }))
                   .Bind(input => IO.liftAsync(env => input.CopyToAsync(written, env.Token).ToUnit())).Bracket(), FileWriteMode.CreateNew)
           select copied;
}

internal static class QueueInspection {
    private sealed record Reading(ViewSet Views, QueueTarget Target, QueueSettings Settings, bool OtherBusy, RenderFindings Findings, long Bytes);
    private sealed record Observation(bool Visible = false, long Revision = 0, Option<Reading> Measured = default) {
        internal Observation Invalidated => this with { Revision = Revision + 1, Measured = None };
    }

    private static readonly ConditionalWeakTable<RhinoDoc, Atom<Observation>> s_readings = [];
    private static readonly Atom<(uint Serial, long Revision)> s_changed = Atom((0u, 0L));

    internal static HostEvent<uint> Changed { get; } = (ViewList.Marks + Contents.Changes.Marks() + ContentEvent.Family.Of<ContentEvent.EnvironmentChosen>().Marks()
        + DocumentEvents.BlocksChanged.Marks() + DocumentEvents.MaterialsChanged.Marks()
        + DocumentEvents.PropertiesChanged.Marks() + DocumentEvents.Saved.Marks()).Choose(serial =>
            Optional(RhinoDoc.FromRuntimeSerialNumber(serial)).Map(doc => {
                _ = Of(doc).Swap(static state => state.Invalidated);
                return serial;
            })) + HostEvent.Of(s_changed).Choose(static mark => Some(mark.Serial));

    private static Atom<Observation> Of(RhinoDoc doc) => s_readings.GetValue(doc, static _ => Atom(new Observation()));

    internal static IO<bool> Visible(RhinoDoc doc) => Of(doc).ValueIO.Map(static state => state.Visible);

    internal static IO<Unit> Observe(RhinoDoc doc, ShownInterface<Workspace> panel) {
        Atom<Observation> cache = Of(doc);
        static bool Demanded(SessionState state) => !state.Hidden && state.Layout.Tool == PanelInterface.Views
            && state.Layout.Panel != PanelState.Closed && state.Layout.Panel != PanelState.Collapsed;

        IO<Unit> Update(SessionState state)
            => cache.ValueIO.Bind(prior => when(prior.Visible != Demanded(state),
                cache.SwapIO(current => current.Invalidated with { Visible = Demanded(state) }).Map(unit) >> Signal(doc)).As());

        return HostEvent.Of(panel.Session.Changed).Distinct(static _ => unit, Demanded).Within(Update)
            >> HostEvent.Of(LookLibrary.Of(doc).Changed).PerTurn().Within(_ => cache.ValueIO.Bind(state => state.Visible ? Refresh(doc) : unitIO))
            >> panel.Session.Shown.Bind(Update);
    }

    internal static IO<Unit> Refresh(RhinoDoc doc)
        => Of(doc).SwapIO(static state => state.Invalidated).Map(unit) >> Signal(doc);

    private static IO<Unit> Signal(RhinoDoc doc)
        => s_changed.SwapIO(mark => (doc.RuntimeSerialNumber, mark.Revision + 1)).Map(unit);

    internal static IO<(RenderFindings Findings, long RequiredBytes)> Measure(RhinoDoc doc, ViewSet views, QueueTarget target, QueueSettings settings, bool otherBusy) {
        Atom<Observation> rows = Of(doc);
        return from prior in rows.ValueIO
               from measured in prior.Measured.Filter(held => held.Views == views && held.Target == target && held.Settings == settings && held.OtherBusy == otherBusy)
                   .Match(Some: IO.pure, None: () =>
                       (from plan in QueuePlan.Inspect(doc, views, settings)
                        from found in QueueChecks.Measured(plan, views, target, settings, otherBusy ? Seq(RenderCheck.RhinoIdle) : [])
                        select new Reading(views, target, settings, otherBusy, found.Findings, found.RequiredBytes))
                       | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled), error => IO.pure(new Reading(views, target, settings, otherBusy,
                           new RenderFindings([new RenderFinding(CheckGrade.Refusal, error) { Jobs = error.FoldM(leaf => leaf is Fault<FinishingReason> fault ? fault.Index.ToSeq() : Seq<int>()).As().Take(1).Strict() }]), 0L))))
               from stored in rows.SwapMaybeIO(current => Conversions.Present(
                   current.Revision == prior.Revision && current.Measured != Some(measured), current with { Measured = Some(measured) }))
               select (measured.Findings, measured.Bytes);
    }
}
