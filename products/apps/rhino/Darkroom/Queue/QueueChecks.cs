using System.ComponentModel;
using System.Runtime.CompilerServices;
using Darkroom.Grading;
using Darkroom.Looks;
using Rasm.Editing;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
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

namespace Darkroom.Queue;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class QueueChecks {
    [Description("What only the Mac that renders can answer, so a folder of jobs is not asked it")]
    private static readonly Seq<RenderCheck> s_machine = [RenderCheck.RendererInstalled, RenderCheck.RhinoIdle, RenderCheck.GpuAvailable, RenderCheck.Memory, RenderCheck.AutoSaveOff];

    // --- [FINDINGS]

    public static IO<Seq<RenderFinding>> Find(QueuePlan plan, ViewSet set, QueueTarget target, QueueSettings settings, params Seq<RenderCheck> without)
        => Measured(plan, set, target, settings, without).Map(static result => result.Findings);

    internal static IO<(Seq<RenderFinding> Findings, long RequiredBytes)> Measured(
        QueuePlan plan, ViewSet set, QueueTarget target, QueueSettings settings, params Seq<RenderCheck> without)
        => from found in plan.Checked.Check(Some(Checks(set, target, without))).OnMainThread
           from drawn in plan.Entries.MapM(row => Drawn(plan, row))
           let separated = (found.Map(finding => Listed(plan, finding)) + drawn.Flatten()).Partition(IsMissingAsset)
           let rows = plan.Refusals + separated.Second
           let passing = plan.Without(Refused(rows))
           from assets in Assets(passing, separated.First)
           let repeated = Repeated(passing.Without(Refused(assets)), set)
           from required in target is QueueTarget.JobFile ? IO.pure((Kept: 0L, Delivery: 0L, Refusals: Seq<RenderFinding>()))
               : passing.Without(Refused(assets + repeated)).RequiredStorage(set, settings)
           from kept in required.Kept > 0 ? KeptSpace(settings, required.Kept).Find(plan.Checked).OnMainThread : IO.pure(Seq<RenderFinding>())
           from delivery in required.Delivery > 0 ? RenderCheck.Space.Find(plan.Checked with { Reserve = settings.FreeSpace, Required = required.Delivery }).OnMainThread : IO.pure(Seq<RenderFinding>())
           let tight = (kept + delivery).Map(finding => finding with { Refuses = finding.Refuses && set.Entries.Count <= 1 })
           select (rows + assets + repeated + required.Refusals + tight, long.CreateSaturating((Int128)required.Kept + required.Delivery));

    internal static HashSet<int> Refused(Seq<RenderFinding> findings)
        => toHashSet(findings.Filter(static finding => finding.Refuses).Bind(static finding => finding.Jobs));

    internal static Seq<RenderFinding> Global(Seq<RenderFinding> findings) => findings.Filter(static finding => finding.Jobs.IsEmpty).Strict();

    internal static IO<Seq<RenderFinding>> Preflight(RhinoDoc doc, ViewList queue)
        => from settings in QueueSettings.Read
           from set in ViewSet.Of(doc, queue)
           from plan in QueuePlan.Inspect(doc, set, settings)
           from found in Find(plan, set, queue.Target, settings)
           select found;

    internal static RenderFinding Refusal(RhinoDoc doc, QueuedRender entry, int index, Error error)
        => new(error, Refuses: true) {
            Jobs = [index], Remedy = TurnOff(doc, entry),
        };

    private static Seq<RenderCheck> Checks(ViewSet set, QueueTarget target, Seq<RenderCheck> without)
        => [
            .. RenderCheck.Standard.Filter(check => check != RenderCheck.Space && !(target is QueueTarget.JobFile ? without + s_machine : without).Exists(held => held == check)),
            new RenderCheck(plan => IO.lift(() => Conversions.Present(set.Entries.IsEmpty,
                new RenderFinding(Fault.Of(FinishingReason.NoActiveEntries, plan.Document.Name), Refuses: true)).ToSeq()).OnMainThread),
            .. target switch {
                QueueTarget.JobFile { Folder: var folder } => Seq(RenderCheck.CopiedTo(folder)),
                QueueTarget.OtherRhino { Quits: true } => Seq(Untitled),
                QueueTarget.Here or QueueTarget.OtherRhino => [],
            },
        ];

    private static RenderCheck KeptSpace(QueueSettings settings, long requiredKeptBytes)
        => new(plan => KeptFrames.Folder.Bind(folder =>
            RenderCheck.Space.Find(plan with {
                Outputs = [new FileOutput(new OutputFolder.Absolute(folder), new Stem.DocumentName())],
                Reserve = settings.FreeSpace,
                Required = requiredKeptBytes,
            })));

    [Description("A finding by the places its views have in the list. One about all of several views is about the run")]
    private static RenderFinding Listed(QueuePlan plan, RenderFinding finding)
        => finding.Jobs.Map(at => plan.Entries[at]).Strict() switch {
            [var only] => finding with { Jobs = [only.Index], Remedy = finding.Remedy || Some(TurnOff(plan.Checked.Document, only.Entry)) },
            var rows => finding with { Jobs = rows.Count == plan.Entries.Count ? [] : rows.Map(static row => row.Index).Strict() },
        };

    [Description("Whether the look of a view can be drawn at its size, and which frames it reads that nobody has rendered")]
    private static IO<Seq<RenderFinding>> Drawn(QueuePlan plan, QueuePlan.PlannedView row)
        => QueuePlan.Recover(
            from size in plan.Extent(row)
            from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
            from run in GradeEffect.Run(Some(plan.Checked.Document), row.Grade)
            from drawable in run.Drawable(extent)
            from read in row.Grade.Needs.Shot && row.Entry.Series.IsSome ? Unrendered(row) : IO.pure(Seq<RenderFinding>())
            select read, error => [Refusal(plan.Checked.Document, row.Entry, row.Index, error)]);

    private static IO<Seq<RenderFinding>> Unrendered(QueuePlan.PlannedView row)
        => KeptFrames.Index(row.Entry.Id).Map(kept => {
            Seq<int> planned = row.Job.Frames.Choose(static moment => moment.Number).Map(static number => number.To()).Strict();
            HashSet<int> held = toHashSet(planned + kept.Map(static print => print.Moment.To()));
            Seq<int> absent = toSeq(Range(0, planned.Max(0))).Filter(number => !held.Contains(number)).Strict();
            return (absent.Head, absent.Last).Apply((first, last) => new RenderFinding(
                Fault.Of(FinishingReason.Unrendered, (row.Entry.Label, first + 1, last + 1))) { Jobs = [row.Index] }).As().ToSeq();
        });

    private static (string Caption, IO<Unit> Run) TurnOff(RhinoDoc doc, QueuedRender entry)
        => (Wording.Write(LocalText.Culture, "Check.TurnOff"),
            ViewList.Of(doc).Write(new Commit<ViewList>(Wording.Write(LocalText.Culture, "Undo.View.Off", ("view", entry.Label)),
                queue => queue.Entries.Find(held => held.Id == entry.Id).ToFin(Fault.Of(FinishingReason.Missing, entry.Id))
                    .Map(held => queue.Replaced(held with { Active = false })))));

    [Description("Views whose files would replace each other, as they go by one name")]
    private static Seq<RenderFinding> Repeated(QueuePlan plan, ViewSet set)
        => !set.Output.Overwrite ? [] : toSeq(plan.Entries
            .Choose(static row => row.Job.Output.Map(output => (Row: row, Name: string.Join(' ', (output.Stem.Of(set.Document).ToSeq() + output.Scope).Map(static part => part.To())))))
            .GroupBy(static row => row.Name, static row => row.Row, StringComparer.OrdinalIgnoreCase))
            .Filter(static views => views.Skip(1).Any())
            .Bind(views => toSeq(views).Map(row => Refusal(plan.Checked.Document, row.Entry, row.Index, Fault.Of(RhinoReason.Taken, views.Key)))).Strict();

    // --- [ASSETS]

    private static bool IsMissingAsset(RenderFinding finding)
        => !finding.Reason.FoldM(leaf => guard<Seq>(leaf is Fault<RhinoReason> { Reason: var reason } fault
            && ((finding.Asset.IsSome && reason == Some(RhinoReason.Missing))
                || (finding.Owner.IsSome && (reason == Some(RhinoReason.Unreadable)
                    || (reason == Some(RhinoReason.Mismatched) && fault.Subject is ValueTuple<string, Option<string>>)))))).As().IsEmpty;

    private static IO<Seq<RenderFinding>> Assets(QueuePlan plan, Seq<RenderFinding> findings)
        => findings.IsEmpty || plan.Entries.IsEmpty ? IO.pure(Seq<RenderFinding>()) :
            from objects in IO.lift(() => toHashMap(findings.Bind(static finding => finding.Objects).Distinct()
                .Choose(id => Optional(plan.Checked.Document.Objects.FindId(id)?.Geometry).Map(static geometry => geometry.GetBoundingBox(accurate: false))
                    .Filter(static box => box.IsValid).Map(box => (id, box))))).OnMainThread
            from views in plan.Entries.MapM(row => Cameras(plan.Checked.Document, row.Entry, row.Job.Frames, row.Job.Job.Camera).Map(cameras => (Row: row, Cameras: cameras)))
            from name in IO.lift(() => plan.Checked.Document.Name).OnMainThread
            select findings.Map(finding => (Finding: finding, Bounds: finding.Objects.Choose(objects.Find).Strict()))
                .Bind(asset => views.Filter(row => (asset.Finding.Jobs.IsEmpty || asset.Finding.Jobs.Exists(index => index == row.Row.Index))
                        && (row.Cameras.IsEmpty || asset.Bounds.IsEmpty || row.Cameras.Exists(camera => RenderRegion.Around(camera, asset.Bounds, 0, 1).IsSome)))
                    .Map(row => Missing(plan.Checked.Document, name, row.Row.Entry, asset.Finding, row.Row.Index)));

    private static IO<Seq<CameraView>> Cameras(RhinoDoc doc, QueuedRender entry, Seq<JobFrame> moments, Option<CameraView> opening)
        => (moments.IsEmpty || moments.Exists(static moment => moment.Camera.IsNone)
                ? opening.Match(Some: IO.pure, None: () => entry.Camera(doc)).Map(static camera => Seq(camera))
                : IO.pure(Seq<CameraView>())).Bind(cameras => IO.lift((cameras + moments.Choose(static moment => moment.Camera)).Distinct()
                    .Traverse(camera => entry.OutputCamera(camera)
                        .Bind(sized => entry.Overscan > 0d ? sized.Overscanned(entry.Overscan).Map(static frame => frame.Padded) : sized)).As()))
            | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled), static _ => IO.pure(Seq<CameraView>()));

    private static RenderFinding Missing(RhinoDoc doc, string name, QueuedRender entry, RenderFinding finding, int index) {
        string path = (finding.Asset || finding.Owner).IfNone(finding.Reason.Message);
        string file = Path.GetFileName(path.Replace('\\', '/'));
        return finding with {
            Jobs = [index],
            Asset = Some(path),
            Refuses = true,
            Reason = Error.New(Wording.Write(LocalText.Culture, "Notice.View.Missing",
                ("view", entry.Label), ("file", file), ("owner", finding.Owner.IfNone(name))), finding.Reason),
            Remedy = finding.Remedy.Map(remedy => (remedy.Caption, remedy.Run >> Relinked(doc, path, file))),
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
        .Map(static open => new RenderFinding(Fault.Of(FinishingReason.Edited, open.RuntimeSerialNumber), Refuses: true) {
            Remedy = (Wording.Write(LocalText.Culture, "Check.SaveTitled"), Saved),
        }).Strict()).OnMainThread);
}

internal static class QueueInspection {
    private sealed record Reading(ViewSet Views, QueueTarget Target, QueueSettings Settings, bool OtherBusy, Seq<RenderFinding> Findings, long Bytes);
    private sealed record Observation(bool Visible = false, long Revision = 0, Option<Reading> Measured = default) {
        internal Observation Invalidated => this with { Revision = Revision + 1, Measured = None };
    }

    private static readonly ConditionalWeakTable<RhinoDoc, Atom<Observation>> s_readings = [];
    private static readonly Atom<(uint Serial, long Revision)> s_changed = Atom((0u, 0L));

    internal static HostEvent<uint> Changed { get; } = (ViewList.Marks + Contents.Changes.Marks() + RenderEvents.EnvironmentChosen.Marks()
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

    internal static IO<(Seq<RenderFinding> Findings, long RequiredBytes)> Measure(RhinoDoc doc, ViewSet views, QueueTarget target, QueueSettings settings, bool otherBusy) {
        Atom<Observation> rows = Of(doc);
        return from prior in rows.ValueIO
               from measured in prior.Measured.Filter(held => held.Views == views && held.Target == target && held.Settings == settings && held.OtherBusy == otherBusy)
                   .Match(Some: IO.pure, None: () =>
                       (from plan in QueuePlan.Inspect(doc, views, settings)
                        from found in QueueChecks.Measured(plan, views, target, settings, otherBusy ? Seq(RenderCheck.RhinoIdle) : [])
                        select new Reading(views, target, settings, otherBusy, found.Findings, found.RequiredBytes))
                       | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled), error => IO.pure(new Reading(views, target, settings, otherBusy,
                           [new RenderFinding(error, Refuses: true) { Jobs = error.FoldM(leaf => leaf is Fault<FinishingReason> fault ? fault.Index.ToSeq() : Seq<int>()).As().Take(1).Strict() }], 0L))))
               from stored in rows.SwapMaybeIO(current => Conversions.Present(
                   current.Revision == prior.Revision && current.Measured != Some(measured), current with { Measured = Some(measured) }))
               select (measured.Findings, measured.Bytes);
    }
}
