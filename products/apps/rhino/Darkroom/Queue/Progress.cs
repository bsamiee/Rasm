using System.Diagnostics;
using System.Drawing;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using Darkroom.Chain;
using Darkroom.Output;
using Foundation;
using NodaTime;
using NodaTime.TimeZones;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.Commands;
using Rhino.Render;
using Thinktecture.Text.Json.Serialization;

namespace Darkroom.Queue;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
[JsonConverter(typeof(ThinktectureJsonConverterFactory))]
internal sealed partial class RunEnd {
    public static readonly RunEnd Succeeded = new("succeeded");
    public static readonly RunEnd Stopped = new("stopped");
    public static readonly RunEnd Failed = new("failed");
}

[RegularUnion]
internal abstract partial record RunState {
    public Fin<Unit> Free
        => Switch<Fin<Unit>>(idle: static _ => unit, active: static active => Fault.Of(DarkroomReason.Running, active.ProcessId), crashed: static _ => unit);

    public sealed record Idle : RunState;
    public sealed record Active(int ProcessId) : RunState;
    public sealed record Crashed : RunState;
}

internal sealed record Relaunch(string Job, QueueProgress Checkpoint) {
    public bool Matches(QueueProgress current) => current == Checkpoint;
}

internal sealed record QueueRun(
    DocumentSource Source, Option<string> Job, bool Resume, Func<RhinoDoc, Option<QueueProgress>, IO<RenderBatch>> Plan);

internal sealed record QueueDocument(Option<string> Path, uint Serial) {
    public static IO<QueueDocument> Of(RhinoDoc doc)
        => IO.lift(() => new QueueDocument(Conversions.Present(doc.Path).Map(System.IO.Path.GetFullPath), doc.RuntimeSerialNumber)).OnUiThread();

    public bool Matches(QueueDocument current, bool sameProcess)
        => sameProcess ? Serial == current.Serial : Path.Exists(path => current.Path.Exists(other => string.Equals(path, other, StringComparison.Ordinal)));
}

internal sealed record EntryProgress(Option<SequenceNumber> Last, Seq<NodaTime.Duration> Times, HashMap<Seq<NamePart>, OutputVersion> Versions) {
    public static EntryProgress Unstarted { get; } = new(None, [], HashMap<Seq<NamePart>, OutputVersion>());

    public Option<FramePublication> Pending { get; init; }
}

internal sealed record QueueProgress(
    Option<string> Job, int ProcessId, Instant ProcessStart, int Retries, NodaTime.Duration Delay, Option<RunEnd> Ended, HashMap<UInt128, EntryProgress> Entries) {

    // --- [STATE]

    public bool Succeeded => Ended.Exists(static end => end == RunEnd.Succeeded);

    public long Completed => Entries.Values.Sum(static entry => (long)entry.Times.Count);

    public Option<Relaunch> Relaunch => Job.Map(job => new Relaunch(job, this));

    public Option<QueueDocument> Document { get; init; }

    public bool Resumes(Option<string> job, QueueDocument document, int process, Instant started)
        => !Succeeded && Job == job && Document.Match(
            Some: prior => prior.Matches(document, job.IsNone && ProcessId == process && ProcessStart == started),
            None: () => job.IsSome);

    public static IO<Option<QueueProgress>> Resumed(Option<QueueProgress> prior, Option<string> job, QueueDocument document, bool resume)
        => !resume || prior.IsNone
            ? IO.pure(Option<QueueProgress>.None)
            : (from process in use(Process.GetCurrentProcess)
               select prior.Filter(progress => progress.Resumes(job, document, process.Id, process.StartTime.ToUniversalTime().ToInstant()))).Bracket();

    // --- [FILES]

    public static IO<FileStream> Acquire(OutputPath path) => use(() => File.Open($"{(string)path}.lock", FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None));

    public static IO<Option<QueueProgress>> Read(OutputPath path) => FilePublication.Read(path, ProgressRecord.s_info, static record => Fin.Succ(new QueueProgress(
        record.Job, record.ProcessId, record.ProcessStart, record.Retries, record.Delay, record.Ended, toHashMap(record.Entries.Map(static entry =>
            (entry.Key, new EntryProgress(entry.Last, entry.Times, toHashMap(entry.Versions.Map(static row => (row.Scope, row.Number)))) { Pending = entry.Pending })))) {
        Document = record.Document,
    }));

    public static IO<Unit> Write(OutputPath path, QueueProgress progress)
        => FilePublication.Write(
            path,
            new ProgressRecord(progress.Job, progress.ProcessId, progress.ProcessStart, progress.Retries, progress.Delay, progress.Ended,
                [.. progress.Entries.AsIterable().Map(static row => new ProgressRecord.Entry(
                    row.Key,
                    row.Value.Last,
                    row.Value.Times,
                    [.. row.Value.Versions.AsIterable().Map(static version => new ProgressRecord.Version(version.Key, version.Value))]) {
                    Pending = row.Value.Pending,
                })]) { Document = progress.Document },
            ProgressRecord.s_info);

    public static IO<QueueProgress> Started(Option<string> job, QueueDocument document, RenderBatch batch, Option<QueueProgress> resumed, QueueSettings settings)
        => (from self in use(Process.GetCurrentProcess)
            select new QueueProgress(
                job,
                self.Id,
                self.StartTime.ToUniversalTime().ToInstant(),
                resumed.Map(static record => record.Retries).IfNone(settings.Retries),
                settings.Delay,
                None,
                toHashMap(batch.Entries.Map(entry => (entry.Key, resumed.Bind(record => record.Entries.Find(entry.Key)).IfNone(EntryProgress.Unstarted) with {
                    Versions = toHashMap(entry.Outputs.Choose(static output => output.Version.Map(version => (output.Name.Scope, version)))),
                })))) { Document = Some(document) }).Bracket();

    public static IO<(QueueSettings Settings, Option<QueueProgress> Prior, RunState State)> Observed(QueueContext context)
        => from settings in context.Settings
           from prior in Read(context.Record)
           from state in prior.Filter(static held => held.Ended.IsNone).Match(
               Some: held =>
                   from heard in IO.lift(() => File.GetLastWriteTimeUtc(context.Record).ToInstant())
                   from now in IO.lift(context.Clock.GetCurrentInstant)
                   from live in Live(held)
                   select live && now - heard < settings.Heartbeat.Silence ? (RunState)new RunState.Active(held.ProcessId) : new RunState.Crashed(),
               None: static () => IO.pure<RunState>(new RunState.Idle()))
           select (settings, prior, state);

    private static IO<bool> Live(QueueProgress record)
        => (from process in use(() => Process.GetProcessById(record.ProcessId)) select process.StartTime.ToUniversalTime().ToInstant() == record.ProcessStart).Bracket()
            | @catch(static error => error.HasException<ArgumentException>() || error.HasException<InvalidOperationException>(), static _ => IO.pure(value: false));
}

internal sealed record ProgressRecord(Option<string> Job, int ProcessId, Instant ProcessStart, int Retries, NodaTime.Duration Delay, Option<RunEnd> Ended, Seq<ProgressRecord.Entry> Entries) {
    internal static readonly JsonTypeInfo<ProgressRecord> s_info = ArchivableDictionaries.Info<ProgressRecord>();

    public Option<QueueDocument> Document { get; init; }

    internal sealed record Entry(UInt128 Key, Option<SequenceNumber> Last, Seq<NodaTime.Duration> Times, Seq<Version> Versions) {
        public Option<FramePublication> Pending { get; init; }
    }

    internal sealed record Version(Seq<NamePart> Scope, OutputVersion Number);
}

// --- [SERVICES] ------------------------------------------------------------------------

internal static partial class SafeNativeMethods {

    // --- [LAYOUTS]

    private readonly struct TimeValue {
        public readonly CLong Seconds;
        public readonly int Microseconds;
    }

    private readonly struct ResourceUsage {
        public readonly TimeValue UserTime;
        public readonly TimeValue SystemTime;
        public readonly CLong MaxResidentSetSize;
        public readonly CLong IntegralSharedMemorySize;
        public readonly CLong IntegralUnsharedDataSize;
        public readonly CLong IntegralUnsharedStackSize;
        public readonly CLong PageReclaims;
        public readonly CLong PageFaults;
        public readonly CLong Swaps;
        public readonly CLong BlockInputs;
        public readonly CLong BlockOutputs;
        public readonly CLong MessagesSent;
        public readonly CLong MessagesReceived;
        public readonly CLong SignalsReceived;
        public readonly CLong VoluntaryContextSwitches;
        public readonly CLong InvoluntaryContextSwitches;
    }

    // --- [IMPORTS]

    private const int UsageOfSelf = 0;

    [LibraryImport("/usr/lib/libSystem.B.dylib", SetLastError = true)]
    private static partial int getrusage(int who, out ResourceUsage usage);

    internal static Fin<long> MaxResidentSetSize()
        => getrusage(UsageOfSelf, out ResourceUsage usage) is 0
            ? usage.MaxResidentSetSize.Value
            : Fault.Of(DarkroomReason.SystemCall, (nameof(getrusage), Marshal.GetLastPInvokeError()));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class QueueRuns {

    // --- [EXECUTION]

    public static IO<Unit> Run(QueueContext context, IO<QueueRun> request,
        Option<(Relaunch Request, IO<Unit> OnClaim)> retry = default)
        => (from lease in QueueProgress.Acquire(context.Record)
            from observed in QueueProgress.Observed(context)
            from ran in when(retry.ForAll(relaunch => observed.Prior.Exists(relaunch.Request.Matches)),
                request.Bind(run => Documents.With(run.Source, doc =>
                    Running(context, doc, run.Job, run.Resume, prior => run.Plan(doc, prior), observed, retry.Map(static relaunch => relaunch.OnClaim))))).As()
            select unit).Bracket().Fork().Bind(static forked => forked.Await);

    private static IO<Unit> Running(QueueContext context, RhinoDoc doc, Option<string> job, bool resume, Func<Option<QueueProgress>, IO<RenderBatch>> plan,
        (QueueSettings Settings, Option<QueueProgress> Prior, RunState State) observed, Option<IO<Unit>> onClaim)
        => (from free in onClaim.IfNone(() => IO.lift(observed.State.Free))
            let settings = observed.Settings
            from document in QueueDocument.Of(doc)
            from resumed in QueueProgress.Resumed(observed.Prior, job, document, resume)
            from batch in plan(resumed).OnUiThread()
            from started in QueueProgress.Started(job, document, batch, resumed, settings)
            from held in atomIO(started)
            from began in IO.lift(context.Clock.GetTimestamp)
            from ran in (from written in QueueProgress.Write(context.Record, started)
                         from noticed in unless(resumed.IsSome, context.Notify(new QueueEvent.Started(batch.Entries.Count, batch.Frames))).As()
                         let render = Heartbeat(context, settings.Heartbeat).Bind(_ => Frames(context, doc, batch, held, settings.Heartbeat.Silence,
                             resumed.IsSome, resumed.IsNone && settings.SampleEstimate && batch.Entries.Count > 1 ? SampledFrames : 0)).Bracket()
                         from rendered in settings.KeepAwake
                             ? use(IO.lift(static () => NSProcessInfo.ProcessInfo.BeginActivity(NSActivityOptions.UserInitiated, Session.Activities.Name)),
                                 static activity => NSProcessInfo.ProcessInfo.EndActivity(activity)).Bind(_ => render).Bracket()
                             : render
                         from closed in Closed(context, held, began, RunEnd.Succeeded, static (record, elapsed) => new QueueEvent.Complete(record.Completed, elapsed))
                         select rendered)
                    .Catch(error => (Stopping(error)
                        ? Closed(context, held, began, RunEnd.Stopped, static (record, _) => new QueueEvent.Stopped(record.Completed))
                        : Closed(context, held, began, RunEnd.Failed, (_, _) => new QueueEvent.Failed(error))) >> IO.fail<Unit>(error))
                    .Bind(_ => when(
                        settings.ShutDownAfterSuccess,
                        use(IO.lift(static () => Conversions.Required(Process.Start(
                                new ProcessStartInfo("osascript", ["-e", "delay 60", "-e", """tell application "System Events" to shut down"""]) { UseShellExecute = false, CreateNoWindow = true }))))
                            .Map(static _ => unit)
                            .Bracket()).As())
            select unit).Bracket();

    private static bool Stopping(Error error)
        => error.Is(Errors.Cancelled) || error.AsIterable().Exists(static cause => cause is Fault<RhinoReason> fault && fault.Reason == RhinoReason.Exited);

    private static IO<ForkIO<Unit>> Heartbeat(QueueContext context, QueueHeartbeat heartbeat)
        => use(IO.lift(() => File.SetLastWriteTimeUtc(context.Record, context.Clock.GetUtcNow().UtcDateTime))
            .Catch(static error => IO.lift(() => Session.Failed(error)))
            .As()
            .Repeat(Schedule.spaced(heartbeat.Interval.ToTimeSpan()))
            .Fork(), static fork => fork.Cancel);

    private static IO<Unit> Closed(QueueContext context, Atom<QueueProgress> held, long began, RunEnd end, Func<QueueProgress, NodaTime.Duration, QueueEvent> notice)
        => (from record in Checkpoint(context, held, was => was with { Ended = Some(end) })
            from elapsed in IO.lift(() => context.Clock.GetElapsedTime(began).ToDuration())
            from published in context.Notify(notice(record, elapsed))
            select unit).Uninterruptible();

    // --- [FRAMES]

    private const string RenderCommand = "Render";

    private const int SampledFrames = 2;

    private sealed record Pending(QueueEntry<OutputPath> Entry, Seq<(SequenceNumber Number, Seq<QueueOutput<OutputPath>> Outputs)> Frames);

    private sealed record Request(Pending Run, Conduit<Fin<Unit>, Fin<Unit>> Reply);

    private sealed record RunScope(QueueContext Context, RhinoDoc Doc, RenderBatch Batch, Atom<QueueProgress> Held,
        Guid RenderCommandId, NodaTime.Duration ReceiptWait, bool Resuming);

    private static IO<Unit> Frames(QueueContext context, RhinoDoc doc, RenderBatch batch, Atom<QueueProgress> held, NodaTime.Duration receiptWait, bool resuming, int sampled)
        => IO.lift(static () => Conversions.Required(Conversions.Present(Command.LookupCommandId(RenderCommand, searchForEnglishName: true)))).OnUiThread()
            .Bind(render => Mailed(new RunScope(context, doc, batch, held, render, receiptWait, resuming), sampled));

    private static IO<Unit> Listened(Atom<FrameEvents> heard, TimeProvider clock)
        => from began in Subscriptions.Inline<CommandEventArgs>(static h => Command.BeginCommand += h, static h => Command.BeginCommand -= h).Attach(args =>
            from at in IO.lift(clock.GetTimestamp)
            from recorded in heard.SwapIO(was => was.Begin(args.CommandId, args.DocumentRuntimeSerialNumber, at))
            select unit)
           from saved in Subscriptions.Inline<ImageFileEventArgs>(static h => ImageFile.Saved += h, static h => ImageFile.Saved -= h).Attach(args =>
               from at in IO.lift(clock.GetTimestamp)
               from binding in Rimage.Open(args.FileName).Bind(static image => IO.lift(EffectList.State<DarkroomEffect, ChainState>(image)))
                   .Map(static state => Fin.Succ(state.Frame))
                   .Catch(error => IO.pure(Fin.Fail<Option<Guid>>(Fault.Of(RhinoReason.Unreadable, args.FileName, inner: error))))
               from recorded in heard.SwapIO(was => was.Save(args.SessionId, binding, at))
               select unit)
           from finished in Subscriptions.Rendering.Of<RenderingEvent.Finished>().Attach(args =>
               args.Document.Traverse(doc => heard.SwapIO(was => was.Finish(args.Session, doc.RuntimeSerialNumber, args.Succeeded))).As().Map(unit))
           from ended in Subscriptions.Inline<CommandEventArgs>(static h => Command.EndCommand += h, static h => Command.EndCommand -= h).Attach(args =>
               heard.SwapIO(was => was.End(args.CommandId, args.DocumentRuntimeSerialNumber, args.CommandResult)).Map(unit))
           select unit;

    private static IO<Unit> Mailed(RunScope scope, int sampled)
        => (from post in Mailboxes.Idle<Unit, Request>(pending => toSeq(pending.Values).TraverseM(request => Turn(scope, request)).As().Map(unit)).OnUiThread()
            from order in IO.lift(() => Order(scope.Batch, scope.Held.Value, sampled))
            from heads in order.Sampled.TraverseM(run => Requested(post, run)).As()
            from estimate in unless(order.Sampled.IsEmpty, IO.lift(scope.Context.Clock.GetCurrentInstant)
                .Bind(now => scope.Context.Notify(new QueueEvent.Estimate(QueueEstimate.Sampled(scope.Batch, scope.Held.Value, now))))).As()
            from remaining in order.Remaining.TraverseM(run => Requested(post, run)).As()
            select unit).Bracket();

    private static (Seq<Pending> Sampled, Seq<Pending> Remaining) Order(RenderBatch batch, QueueProgress record, int sampled)
        => Parted(batch.Entries.Map(entry => Left(entry, record.Entries.Find(entry.Key).Bind(static held => held.Last))).Strict(), sampled);

    private static (Seq<Pending> Sampled, Seq<Pending> Remaining) Parted(Seq<Pending> runs, int sampled)
        => (Cut(runs, frames => frames.Take(sampled)), Cut(runs, frames => frames.Skip(sampled)));

    private static Seq<Pending> Cut(
        Seq<Pending> runs, Func<Seq<(SequenceNumber Number, Seq<QueueOutput<OutputPath>> Outputs)>, Seq<(SequenceNumber Number, Seq<QueueOutput<OutputPath>> Outputs)>> part)
        => runs.Map(run => run with { Frames = part(run.Frames) }).Filter(static run => !run.Frames.IsEmpty);

    private static Pending Left(QueueEntry<OutputPath> entry, Option<SequenceNumber> done)
        => new(entry, toSeq(entry.Frames.Numbers.Filter(frame => done.ForAll(last => frame > last))
            .GroupJoin(entry.Outputs, static frame => frame, static output => output.Name.Number.IfNone(SequenceNumber.MinValue), static (frame, outputs) => (frame, toSeq(outputs).Strict()))).Strict());

    private static IO<Unit> Requested(Func<Unit, Request, IO<Unit>> post, Pending run)
        => (from reply in use(IO.lift(static () => Conduit.make<Fin<Unit>>()), static open => open.Complete())
            from posted in post(unit, new Request(run, reply))
            from answer in reply.Source.Take(1).Last()
            from ran in IO.lift(answer)
            select ran).Bracket();

    private static IO<Unit> Turn(RunScope scope, Request request)
        => Ran(scope, request.Run).Bind(_ => request.Reply.Post(unit)).Catch(error => request.Reply.Post(error)).As();

    private static IO<Unit> Ran(RunScope scope, Pending run)
        => IO.lift(run.Entry.Rendered).Bind(rendered => RenderSettingsSource.Within(scope.Doc, run.Entry.Settings,
            (from clay in run.Entry.Queued.Clay.Traverse(albedo => ClayMeshProvider.Register(scope.Doc, albedo)).As()
             from sized in Sized(scope.Doc, run.Entry.Queued, rendered)
             from chain in ChainState.Read(scope.Doc)
             from requested in GuideRoles.Requested(scope.Doc, chain.Needs + (run.Entry.Outputs.Exists(static output => output.Target.Position) ? Seq(GuideRole.Depth) : []))
             from framed in Widened(scope.Doc, run.Entry.Queued, rendered, run.Frames.TraverseM(frame => Frame(scope, run.Entry, rendered, chain, frame.Number, frame.Outputs)).As().Map(unit))
             select framed).Bracket()));

    private static IO<Unit> Sized(RhinoDoc doc, QueuedEntry entry, OverscanFrame rendered)
        => RenderSettingsSource.Edit(doc, scope =>
            from sized in IO.lift(() => ignore((scope.Settings.RenderSource, scope.Settings.UseViewportSize, scope.Settings.ImageSize) =
                (entry.Source, false, new Size(rendered.Padded.Width, rendered.Padded.Height))))
            from viewed in entry.View.Traverse(view => IO.lift(() => Viewed(scope.Settings, entry.Source, view))).As()
            select unit);

    private static string Viewed(RenderSettings settings, RenderSettings.RenderingSources source, string view)
        => source switch {
            RenderSettings.RenderingSources.ActiveViewport => view,
            RenderSettings.RenderingSources.SpecificViewport => settings.SpecificViewport = view,
            RenderSettings.RenderingSources.NamedView => settings.NamedView = view,
            RenderSettings.RenderingSources.SnapShot => settings.Snapshot = view,
        };

    private static IO<Unit> Widened(RhinoDoc doc, QueuedEntry entry, OverscanFrame rendered, IO<Unit> frames)
        => entry.Overscan is 0d ? frames : Viewports.With(doc, new ViewportTarget.Active(), held => Cameras.Within(held.Viewport, rendered.Widen, frames));

    private static IO<Unit> Frame(
        RunScope scope, QueueEntry<OutputPath> entry, OverscanFrame rendered, ChainState chain, SequenceNumber frame, Seq<QueueOutput<OutputPath>> outputs)
        => from last in scope.Held.ValueIO
           let destinations = outputs.Map(static output => (string)output.Path).Strict()
           from recovered in last.Entries[entry.Key].Pending.Match(
               Some: pending => IO.lift(Fault.Unless(pending.Frame == frame && pending.Destinations == destinations, DarkroomReason.Unsaved, (entry.Queued.Label, frame)))
                   .Bind(_ => pending.Rendered.IsSome
                       ? pending.Recovered().Map(Some)
                       : pending.Clear().Map(static _ => Option<NodaTime.Duration>.None)),
               None: static () => IO.pure(Option<NodaTime.Duration>.None))
           from completed in recovered.Match(
               Some: duration => Recorded(scope, entry.Key, frame, duration).Map(unit),
               None: () => RenderNext(scope, entry, rendered, chain, frame, outputs, destinations).OnUiThread())
           select completed;

    private static IO<Unit> RenderNext(RunScope scope, QueueEntry<OutputPath> entry, OverscanFrame rendered, ChainState chain,
        SequenceNumber frame, Seq<QueueOutput<OutputPath>> outputs, Seq<string> destinations)
        => from started in IO.lift(scope.Context.Clock.GetTimestamp)
           from reserved in IO.lift(() => new FramePublication(frame, Guid.NewGuid(), destinations))
           from stored in Staged(scope, entry.Key, reserved)
           from opened in reserved.Open()
           let sunWindow = entry.Queued.Sun
           from lit in sunWindow.Bind(window => window.Frames.At((int)frame)).Traverse(moment => RenderSettingsSource.Edit(scope.Doc, held =>
               (from sun in use(() => held.Settings.Sun)
                from site in IO.lift(SunSite.Read(sun))
                from set in site.SetDateTime(sun, moment)
                select set).Bracket())).As()
           from captured in ChainFrame.Captured(scope.Doc, chain, rendered.Padded, sunWindow.Map(_ => NodaTime.Duration.FromSeconds((int)frame / 24d)))
           from completed in captured.Within(scope.Doc, binding => RenderedFrame(scope, entry, reserved, outputs, started, captured.Scene, rendered, binding))
           select completed;

    private static IO<Unit> RenderedFrame(RunScope scope, QueueEntry<OutputPath> entry, FramePublication pending, Seq<QueueOutput<OutputPath>> outputs,
        long started, ChainScene scene, OverscanFrame rendered, Guid binding)
        => from receipt in Render(scope, entry.Queued.Label, pending.Frame, binding)
           from metadata in SaveSource.Metadata(scope.Doc, scope.Context.Clock).OnUiThread()
           from written in (from window in use(Products.Of(() => RenderWindow.FromSessionId(receipt.Session)))
                            let source = new SaveSource(window, scene, rendered, entry.Queued.Region)
                            from encoded in outputs.TraverseM(output => output.Target.FileFormat.Stage(
                                scope.Doc, source, output.Target, metadata, pending.Staged(output.Path))).As()
                            select unit).Bracket().OnUiThread()
           from closed in Documents.RunScript(scope.Doc, "_CloseRenderWindow", echo: false, display: None).OnUiThread()
           from duration in IO.lift(() => scope.Context.Clock.GetElapsedTime(started).ToDuration())
           from staged in pending.Encoded(receipt.Session, duration)
           from checkpoint in Staged(scope, entry.Key, staged)
           from published in staged.Published(entry.Overwrite && !scope.Resuming)
           from finished in IO.lift(scope.Context.Clock.GetTimestamp)
           from resident in IO.lift(SafeNativeMethods.MaxResidentSetSize)
           let timing = new FrameTiming(pending.Frame, started, receipt.Began, receipt.Saved, finished, resident)
           from recorded in Recorded(scope, entry.Key, pending.Frame, timing.Time(scope.Context.Clock))
           from logged in Reported(scope, timing, recorded)
           select unit;

    private static IO<FrameReceipt> Render(RunScope scope, string label, SequenceNumber frame, Guid binding)
        => (from resolved in IO.lift(static () => new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously))
            from completed in IO.lift(static () => new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously))
            from heard in atomIO(new FrameEvents(scope.Doc.RuntimeSerialNumber, scope.RenderCommandId, binding))
            from watched in Subscriptions.Inline<AtomChangedEvent<FrameEvents>, FrameEvents>(
                handler => heard.Change += handler, handler => heard.Change -= handler, static handler => value => handler(sender: null, value))
                .Attach(events =>
                    from finished in when(events.Completed, IO.lift(() => ignore(completed.TrySetResult()))).As()
                    from accepted in when(events.Resolved, IO.lift(() => ignore(resolved.TrySetResult()))).As()
                    select unit)
            from listened in Listened(heard, scope.Context.Clock).OnUiThread()
            from ran in Documents.RunScript(scope.Doc, $"_-{RenderCommand}", echo: false, display: None).OnUiThread()
            from finished in IO.liftAsync(environment => completed.Task.WaitAsync(environment.Token).ToUnit())
            from waited in IO.liftAsync(environment => resolved.Task.WaitAsync(scope.ReceiptWait.ToTimeSpan(), scope.Context.Clock, environment.Token).ToUnit())
                | @catch(static error => error.HasException<TimeoutException>(), IO.pure(unit))
            from events in heard.ValueIO
            from receipt in IO.lift(events.Receipt(label, (int)frame).MapFail(error => Stopping(error) || error.IsType<Fault<DarkroomReason>>()
                ? error : Fault.Of(DarkroomReason.Unsaved, (label, frame), inner: error)))
            select receipt).Bracket();

    private static IO<Unit> Staged(RunScope scope, UInt128 key, FramePublication pending)
        => Checkpoint(scope.Context, scope.Held, was => was with {
            Entries = was.Entries.AddOrUpdate(key, entry => entry with { Pending = Some(pending) }, () => EntryProgress.Unstarted with { Pending = Some(pending) }),
        }).Map(unit);

    private static IO<QueueProgress> Recorded(RunScope scope, UInt128 key, SequenceNumber frame, NodaTime.Duration duration)
        => Checkpoint(scope.Context, scope.Held, was => was with {
            Entries = was.Entries.AddOrUpdate(
                key,
                entry => entry with { Last = Some(frame), Times = entry.Times.Add(duration), Pending = None },
                () => EntryProgress.Unstarted with { Last = Some(frame), Times = Seq(duration) }),
        });

    private static IO<Unit> Reported(RunScope scope, FrameTiming timing, QueueProgress record)
        => from now in IO.lift(scope.Context.Clock.GetCurrentInstant)
           from estimate in IO.lift(() => QueueEstimate.Running(scope.Batch, record, now).Description(BclDateTimeZone.FromTimeZoneInfo(scope.Context.Clock.LocalTimeZone)))
           let stages = string.Join(", ", toSeq(FrameStage.Items).Map(stage => string.Create(CultureInfo.InvariantCulture, $"{stage.Key} {stage.Of(timing, scope.Context.Clock):-H:mm:ss.fff}")))
           let frame = (int)timing.Frame
           from logged in IO.lift(() => Rendered(Session.Logger, frame, stages, timing.MaxResidentSetSize, estimate))
           select unit;

    private static IO<QueueProgress> Checkpoint(QueueContext context, Atom<QueueProgress> held, Func<QueueProgress, QueueProgress> update)
        => (from prior in held.ValueIO
            let record = update(prior)
            from persisted in QueueProgress.Write(context.Record, record)
            from committed in writeIO(held, record)
            select record).Uninterruptible();

    // --- [RESUMPTION]

    public static IO<Option<Relaunch>> Resumable(QueueContext context)
        => (from lease in QueueProgress.Acquire(context.Record)
            from observed in QueueProgress.Observed(context)
            let crashed = observed.State.Map(idle: None, active: None, crashed: observed.Prior.Filter(static record => record.Relaunch.IsSome))
            from relaunch in crashed.Match(
                Some: record => record.Retries > 0
                    ? Claimed(context, record with { Retries = record.Retries - 1 })
                    : (from noticed in context.Notify(new QueueEvent.RetriesExhausted(observed.Settings.Retries))
                       from written in QueueProgress.Write(context.Record, record with { Ended = Some(RunEnd.Failed) })
                       select Option<Relaunch>.None),
                None: static () => IO.pure(Option<Relaunch>.None))
            select relaunch).Bracket();

    private static IO<Option<Relaunch>> Claimed(QueueContext context, QueueProgress record) => QueueProgress.Write(context.Record, record).Map(_ => record.Relaunch);

    // --- [LOGS]

    [LoggerMessage(Level = LogLevel.Information, Message = "render queue frame {Frame}: {Stages}, max resident set size {Resident} bytes, {Estimate}")]
    private static partial void Rendered(ILogger logger, int frame, string stages, long resident, string estimate);
}
