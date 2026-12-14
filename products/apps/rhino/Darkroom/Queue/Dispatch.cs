using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Globalization;
using Darkroom.Output;
using NodaTime;
using NodaTime.Text;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Viewport;
using Rasm.Telemetry;
using Rhino;
using Rhino.Input.Custom;
using Rhino.PlugIns;
using Rhino.Render;

namespace Darkroom.Queue;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
internal sealed partial class PackageUse {
    public static readonly PackageUse JobFile = new("JobFile", quits: false);
    public static readonly PackageUse Handoff = new("Handoff", quits: true);

    public bool Quits { get; }
}

[RegularUnion]
internal abstract partial record QueueTarget {
    private static readonly NamePart s_jobsPart = NamePart.Create("jobs");

    public Option<Packaged> Package => Switch(local: static _ => Option<Packaged>.None, packaged: Some);
    public bool RendersHere => Package.ForAll(static packaged => packaged.Use.Quits);
    public bool Quits => Package.Exists(static packaged => packaged.Use.Quits);

    public static OutputFolder Jobs(OutputFolder folder)
        => folder.Switch<OutputFolder>(
            absolute: static absolute => new OutputFolder.Absolute(Path.Join(absolute.Folder, s_jobsPart)),
            besideDocument: static beside => new OutputFolder.BesideDocument(beside.Segments.Add(s_jobsPart)));

    public sealed record Local() : QueueTarget;
    public sealed record Packaged(OutputFolder Folder, Stem Stem, PackageUse Use) : QueueTarget;
}

internal sealed record QueueContext(OutputPath Record, IO<QueueSettings> Settings, TimeProvider Clock, Func<QueueEvent, IO<Unit>> Notify) {
    public static IO<QueueContext> Open
        => from record in IO.lift(static () => OutputPath.Of(Path.Join(Directory.CreateDirectory(Session.PlugIn.SettingsDirectory).FullName, $"{nameof(QueueProgress)}.json")))
           from sender in NoticeSender.Acquire(QueueSettings.Read.Map(static held => held.Notices), DarkroomPlugIn.Clock)
           select new QueueContext(record, QueueSettings.Read, DarkroomPlugIn.Clock, sender.Notify);
}

internal sealed record QueueRequest(Option<float> Clay, double Overscan, RegionFrame Region, bool Resume) {
    public static QueueRequest Default { get; } = new(None, 0d, RegionFrame.Full, Resume: false);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class Dispatch {

    // --- [REGISTRATION]

    private static readonly CommandDefinition<CommandInput.Run> s_queued = new("DarkroomQueue", new CommandInput.Run(static (doc, _, _) => Edited(doc)));
    private static readonly CommandDefinition<CommandInput.Run> s_renderJob = new("DarkroomRenderJob", new CommandInput.Run(static (_, _, _) => Job));

    public static Seq<PlugInCommand> Commands { get; } = [s_queued, s_renderJob];

    public static IO<Unit> Load
        => IO.lift(static () => Session.Start((
            from context in QueueContext.Open
            from found in QueueRuns.Resumable(context)
            from ran in found.Traverse(relaunch => Relaunched(context, relaunch)).As()
            select unit).Bracket()));

    // --- [EDITS]

    private const float Albedo = 0.8f;

    private static IO<Unit> Edited(RhinoDoc doc)
        => from listed in QueueState.Read(doc).Bind(Shown)
           from capture in OutputCapture.Read(doc)
           let targets = Seq<QueueTarget>(
               new QueueTarget.Local(),
               new QueueTarget.Packaged(QueueTarget.Jobs(capture.Folder), capture.Stem, PackageUse.JobFile),
               new QueueTarget.Packaged(QueueTarget.Jobs(capture.Folder), capture.Stem, PackageUse.Handoff))
           from send in Getters.Stages<QueueRequest, IO<Unit>>(QueueRequest.Default, (request, transitions) =>
               Getters.Choice(doc, new GetterRequest<GetOption, StageStep<QueueRequest, IO<Unit>>>("Add or send render queue entries") {
                   Accept = transitions.Accept with { Nothing = Some(new NothingEntry<StageStep<QueueRequest, IO<Unit>>>(None, transitions.Done(IO.pure(unit)))) },
                   Options = [
                       Added("ActiveView", IO.pure(Seq(QueuePlacement.Active)), doc, request, transitions),
                       Added(
                           "NamedViews",
                           NamedViews.Table.Entries(doc).Map(static entries => entries.Map(static entry => QueuePlacement.Active with { Source = RenderSettings.RenderingSources.NamedView, View = entry.Name })),
                           doc, request, transitions),
                       Added(
                           "Snapshots",
                           Snapshots.Table.Entries(doc).Map(static entries => entries.Map(static entry => QueuePlacement.Active with { Source = RenderSettings.RenderingSources.SnapShot, View = entry.Name })),
                           doc, request, transitions),
                       Added(
                           "SunStudy",
                           (from copy in use(() => doc.AnimationProperties)
                            from window in IO.lift(SunWindow.Read(copy).Bind(found => found.ToFin(Fault.Of(DarkroomReason.SunStudy, doc.Name))))
                            select Seq(QueuePlacement.Active with { Sun = window })).Bracket(),
                           doc, request, transitions),
                       OptionSpec.Of(nameof(request.Clay), OptionType.Toggle(LabelPair.OffOn), request.Clay.IsSome, clay => transitions.Advance(request with { Clay = clay ? Some(Albedo) : None })),
                       OptionSpec.Of(nameof(request.Overscan), OptionType.Number(0d, 1d), request.Overscan, overscan => transitions.Advance(request with { Overscan = overscan })),
                       OptionSpec.Of(nameof(request.Region), OptionType.List(toSeq(RegionFrame.Items), static frame => frame.Key), request.Region, region => transitions.Advance(request with { Region = region })),
                       OptionSpec.Of(nameof(request.Resume), OptionType.Toggle(LabelPair.NoYes), request.Resume, resume => transitions.Advance(request with { Resume = resume })),
                       OptionSpec.Of(nameof(QueueEdit.Remove), OptionType.Integer(1, None), 1, index => new QueueEdit.Remove(HashSet(index - 1)).Committed(doc).Bind(Shown) >> transitions.Advance(request)),
                       OptionSpec.Of(nameof(QueueEdit.Toggle), OptionType.Integer(1, None), 1, index =>
                           QueueState.Read(doc).Bind(state => state.Entries.At(index - 1).ToFin(Fault.Of(DarkroomReason.Unqueued, index)).Match(
                               Succ: entry => new QueueEdit.Toggle(index - 1, !entry.Renders).Committed(doc).Bind(Shown) >> transitions.Advance(request),
                               Fail: transitions.Retry))),
                       OptionSpec.Of(
                           nameof(Send), OptionType.List(targets, static target => target.Switch(local: static _ => nameof(QueueTarget.Local), packaged: static held => held.Use.Key)),
                           targets[0], target => transitions.Done(Send(doc, target, request.Resume))),
                   ],
               }))
           from sent in send
           select unit;

    private static OptionSpec<StageStep<QueueRequest, IO<Unit>>> Added(
        string caption, IO<Seq<QueuePlacement>> placed, RhinoDoc doc, QueueRequest request, StageTransitions<QueueRequest, IO<Unit>> transitions)
        => OptionSpec.Plain(caption, None, hidden: false, _ =>
            from placements in placed
            from extent in SaveSource.Extent(doc)
            let size = new Size(extent.Width, extent.Height)
            from region in RenderSettingsSource.Read(doc, scope =>
                (from frame in use(() => scope.Settings.SafeFrame)
                 select request.Region.Framed(frame, size).Map(area =>
                     new RenderRegion((double)area.Left / size.Width, (double)area.Top / size.Height, (double)area.Right / size.Width, (double)area.Bottom / size.Height))).Bracket())
            from state in new QueueEdit.Add(placements.Map(placement => new QueuedEntry(Renders: true, placement.Source, placement.View, size) {
                Clay = request.Clay, Overscan = request.Overscan, Region = region, Sun = placement.Sun,
            })).Committed(doc)
            from shown in Shown(state)
            from step in transitions.Advance(request)
            select step);

    private static IO<Unit> Shown(QueueState state)
        => IO.lift(() => LanguageExt.List.iter(state.Entries, static (index, entry) => RhinoApp.WriteLine(LocalText.Of(entry.Renders ? "{0}: {1}" : "{0}: {1} (off)", index + 1, entry.Label).Local)));

    // --- [SENDING]

    public static IO<Unit> Send(RhinoDoc doc, QueueTarget target, bool resume)
        => IO.env.Bind(environment => Products.Transfer(
            () => EnvIO.New(token: environment.Token, syncContext: environment.SyncContext),
            scope => (from context in QueueContext.Open
                      from queue in QueueState.Read(doc)
                      from capture in OutputCapture.Read(doc)
                      from settings in Products.Acquired(RenderSettingsSource.Snapshot(doc))
                      from saved in IO.lift(() => Conversions.Present(doc.Path))
                      from plan in IO.lift(QueuePlan.Of(capture, saved, settings, toSeq(queue.Entries).Filter(static entry => entry.Renders)))
                      from stamp in IO.lift(() => context.Clock.ToZonedClock().GetCurrentLocalDateTime())
                      from check in Preflight.Check(context, doc, plan, target).OnUiThread()
                      from cautioned in IO.lift(() => check.Cautions.Iter(static caution => Cautioned(Session.Logger, caution.Message)))
                      from estimated in IO.lift(() => check.Memory.Iter(static (index, bytes) => RhinoApp.WriteLine(LocalText.Of("Entry {0} needs about {1:N0} bytes of memory", index + 1, bytes).Local))).OnUiThread()
                      from verdict in IO.lift(check.Refusals.Traverse(static refusal => Fin.Fail<Unit>(refusal)).As().Map(static _ => unit))
                      select target.Switch(
                          (Context: context, Doc: doc, Plan: plan, Stamp: stamp, Resume: resume, Scope: scope),
                          local: static (state, _) => IO.lift(Unit () => ignore(Session.StartOperationAsync($"{nameof(QueueRuns)}.{nameof(QueueRuns.Run)}",
                              QueueRuns.Run(state.Context, IO.pure(new QueueRun(new DocumentSource.Live(state.Doc), None, state.Resume, state.Plan.Resolved)))
                                  .Scoped(state.Scope.Resources), owned: state.Scope))),
                          packaged: static (state, packaged) => (packaged.Use.Quits
                              ? Handed(state.Context, state.Doc, state.Plan, state.Stamp, state.Resume, packaged.Folder, packaged.Stem)
                              : (from resumed in Resume(state.Context, state.Doc, state.Resume)
                                 from paths in Packed(state.Doc, state.Plan, resumed, packaged.Folder, packaged.Stem, state.Stamp).OnUiThread()
                                 select unit)).Scoped(state.Scope).Finally(IO.lift(state.Scope.Dispose)))).Scoped(scope).Flatten()).Uninterruptible());

    // --- [PACKAGES]

    private static IO<HashMap<PackageFile, OutputPath>> Packed(RhinoDoc doc, QueuePlan plan, Option<QueueProgress> resumed, OutputFolder folder, Stem stem, LocalDateTime stamp)
        => from batch in plan.Resolved(doc, resumed)
           from date in IO.lift(NamePart.Validated(LocalDateTimePattern.ExtendedIso.Format(stamp.With(TimeAdjusters.TruncateToSecond))))
           let files = toSeq(PackageFile.Items)
           from placed in Destinations.Resolve(doc, folder, stem, overwrite: false, OutputConvention.Default, files.Map(file => file.Name(date)))
           let paths = toHashMap(files.Zip(placed, static (file, row) => (file, row.Path)))
           from written in files.TraverseM(file => file.Write(doc, batch, paths[file], paths[PackageFile.Copy])).As()
           select paths;

    // --- [HANDOFF]

    private static IO<Unit> Handed(QueueContext context, RhinoDoc doc, QueuePlan plan, LocalDateTime stamp, bool resume, OutputFolder folder, Stem stem)
        => (from lease in QueueProgress.Acquire(context.Record)
            from saved in IO.lift(static () => Conversions.Rows(RhinoDoc.OpenDocuments())).Bind(static open => open.TraverseM(Exchange.Save).As()).OnUiThread()
            from resumed in Resume(context, doc, resume)
            from paths in Packed(doc, plan, resumed, folder, stem, stamp).OnUiThread()
            from moved in resumed.Traverse(record => QueueProgress.Write(
                context.Record, record with {
                    Job = Some((string)paths[PackageFile.Job]),
                    Document = record.Document.Map(source => source with { Path = Some(Path.GetFullPath(paths[PackageFile.Copy])) }),
                    Ended = record.Ended || Some(RunEnd.Stopped),
                })).As()
            from opened in Opened(paths[PackageFile.Job])
            from quit in Quit.OnUiThread()
            select unit).Bracket();

    private static IO<Option<QueueProgress>> Resume(QueueContext context, RhinoDoc doc, bool resume)
        => from document in QueueDocument.Of(doc)
           from prior in QueueProgress.Read(context.Record)
           from resumed in QueueProgress.Resumed(prior, None, document, resume)
           select resumed;

    private static IO<Unit> Opened(string job)
        => (from variables in IO.lift(() => new Dictionary<string, string?>(StringComparer.Ordinal) {
            [JobVariable] = job,
            [ParentVariable] = Environment.ProcessId.ToString(CultureInfo.InvariantCulture),
        })
            from traced in IO.lift(() => ProcessEnvironment.Inject(variables, Some(Session.Activities.Name)))
            from installed in IO.lift(RhinoApp.GetInstallDirectory)
            from relay in use(Products.Of(() => Process.Start("open", [
                "-n", "-g", "-a", installed.FullName,
                .. variables.SelectMany(static variable => Seq("--env", $"{variable.Key}={variable.Value}")), "--args", "-nosplash", $"-runscript=_{s_renderJob.EnglishName}",
            ])))
            from exited in IO.liftAsync(environment => relay.WaitForExitAsync(environment.Token).ToUnit())
            from opened in IO.lift(() => guard<Error>(relay.ExitCode is 0, () => Fault.Of(DarkroomReason.SystemCall, (installed.FullName, relay.ExitCode))).ToFin())
            select opened).Bracket();

    private static IO<Unit> Quit
        => IO.lift(PlugIn.FlushSettingsSavedQueue).Bind(static _ => IO.lift(static () => RhinoApp.Exit(allowCancel: false)));

    // --- [JOBS]

    private static string JobVariable => ProcessEnvironment.Key(Some(Session.Activities.Name), "RENDER_JOB");

    private static string ParentVariable => ProcessEnvironment.Key(Some(Session.Activities.Name), "RENDER_PARENT");

    private static IO<Unit> Job
        => from path in IO.lift(static () => Conversions.Present(Environment.GetEnvironmentVariable(JobVariable)).ToFin(Fault.Of(DarkroomReason.Unset, JobVariable)))
           from loaded in Loaded(path)
           from parent in IO.lift(Conversions.Present(Environment.GetEnvironmentVariable(ParentVariable))
               .Traverse(static text => int.TryParse(text, NumberStyles.None, CultureInfo.InvariantCulture, out int id) ? Fin.Succ(id) : Fault.Of(DarkroomReason.ProcessId, text)).As())
           from started in IO.lift(Unit () => ignore(Session.StartOperationAsync($"{nameof(Dispatch)}.{nameof(Job)}", (Products.Released(Quit.OnUiThread()) >> (
               from exited in parent.Traverse(static id =>
                   use(Products.Of(() => Process.GetProcessById(id)))
                       .Bind(static process => IO.liftAsync(environment => process.WaitForExitAsync(environment.Token).ToUnit())).Bracket()
                       | @catch(static error => error.HasException<ArgumentException>(), IO.pure(unit))).As()
               from context in QueueContext.Open
               from finished in QueueRuns.Run(context, IO.pure(loaded))
               select finished).Catch(static error => IO.lift(() => Session.Failed(error, s_renderJob.EnglishName)) >> IO.fail<Unit>(error))).Bracket(),
               kind: ActivityKind.Consumer, parent: ProcessEnvironment.Extract(Some(Session.Activities.Name)))))
           select unit;

    internal static IO<Unit> Relaunched(QueueContext context, Relaunch relaunch)
        => from delayed in IO.yieldFor(relaunch.Checkpoint.Delay.ToTimeSpan())
           from claimed in atomIO(value: false)
           from ran in QueueRuns.Run(context, Loaded(relaunch.Job),
                   Some((relaunch, writeIO(claimed, value: true).Map(unit))))
               .Finally(claimed.ValueIO.Bind(static active => when(active, Quit.OnUiThread()).As()))
           select ran;

    private static IO<QueueRun> Loaded(string path)
        => from input in IO.lift(InputPath.Of(path))
           from job in QueueJob.Read(input)
           from copy in IO.lift(InputPath.Of(job.Copy))
           select new QueueRun(new DocumentSource.WorkingCopy(copy), Some((string)input), Resume: true, (doc, _) => job.Batch(doc));

    // --- [LOGS]

    [LoggerMessage(Level = LogLevel.Warning, Message = "render queue caution: {Caution}")]
    private static partial void Cautioned(ILogger logger, string caution);
}
