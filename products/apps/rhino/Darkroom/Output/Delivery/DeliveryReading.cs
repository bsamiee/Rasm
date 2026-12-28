using System.Runtime.CompilerServices;
using System.Text.Json.Serialization;
using System.Threading.Channels;
using Darkroom.Looks;
using Darkroom.Queue.Frames;
using Darkroom.Queue.Planning;
using Darkroom.Queue.Runs;
using NodaTime;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.Skia.Mounting;
using Rasm.Skia.Panels;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using Rhino;

namespace Darkroom.Output.Delivery;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record DeliveryReceipt(Seq<FilePath> Paths, Seq<FileReceipt> Written, Option<StageManifest> Pending) {
    internal static StoreCodec<DeliveryReceipt> Codec { get; } = DictionaryCodec.Info<DeliveryReceipt>();

    internal static IO<FilePath> Located(Guid key) => IO.lift(() => Session.PlugIn.Bind(plugin => FilePath.From(Path.Join(plugin.SettingsDirectory, nameof(DeliveryPlan), $"{key:N}.json"))));

    private static IO<Seq<FileInfo>> Journals
        => Located(Guid.Empty).Bind(static journal => IO.lift(() => new DirectoryInfo(journal.Folder.To()) switch {
            { Exists: true } folder => toSeq(folder.EnumerateFiles("*.json").OrderByDescending(static file => file.LastWriteTimeUtc)).Strict(),
            _ => [],
        }));

    internal static IO<Seq<FolderPath>> Folders
        => from files in Journals
           from receipts in files.MapM(Opened)
           select receipts.Somes().Filter(static receipt => !receipt.Written.IsEmpty)
               .Choose(static receipt => receipt.Paths.Head.Map(static path => path.Folder)).Distinct().Strict();

    internal static IO<long> Bytes => Journals.Map(static files => files.Sum(static file => file.Length));

    internal static IO<Unit> Clear
        => from files in Journals
           from receipts in files.MapM(static file => Opened(file).Map(receipt => (File: file, Unfinished: receipt.Exists(static held => held.Pending.IsSome))))
           from cleared in IO.lift(() => receipts.Filter(static row => !row.Unfinished).Iter(static row => row.File.Delete()))
           select cleared;

    private static IO<Option<DeliveryReceipt>> Opened(FileInfo file)
        => IO.lift(FilePath.From(file.FullName)).Bind(static path => FilePublication.Read(path, Codec))
           | @catch(static error => error.IsExpected && !error.IsCancellation && !error.Is(Errors.Cancelled),
               static error => IO.lift(() => Session.Failed(error)).Map(static _ => Option<DeliveryReceipt>.None));

    internal IO<Seq<FileReceipt>> Confirmed(Rasm.Storage.Store store, Seq<FileReceipt> recovered = default)
        => (recovered + Pending.Map(static held => held.Receipts).IfNone([]) + Written).Distinct()
            .MapM(receipt => store.Run(receipt.Confirm()).Map(found => Conversions.Present(found, receipt)))
            .Map(static rows => toSeq(rows.Somes().DistinctBy(static receipt => receipt.Key, StringComparer.Ordinal)).Strict());

    internal IO<DeliveryReceipt> Resume(Rasm.Storage.Store store, string stage, Option<Precondition> condition)
        => from pending in Pending.Traverse(held => store.Run(held.Recover(condition))).As()
           from recovered in store.Run(StagedSet.Recover(stage, NodaTime.Duration.Zero, condition))
           from confirmed in Confirmed(store, (pending.Flatten().ToSeq() + recovered).Filter(static held => held.State is StageState.Published).Bind(static held => held.Receipts))
           select this with { Pending = None, Written = confirmed };

    [JsonIgnore]
    internal HashMap<string, FileReceipt> Indexed => toHashMap(Written.Map(static receipt => (receipt.Key, receipt)));
}

internal sealed record DeliveryReading(Option<(int Done, int Total)> Active, Option<FolderPath> Folder, Option<Error> Failure) {
    private sealed class DeliverySession {
        internal Channel<Unit> Gate { get; } = Channel.CreateBounded<Unit>(1);
        internal StateSource<DeliveryReading> Source { get; } = StateSource.Held(Idle);
        internal Atom<Planning> Preview { get; } = Atom(new Planning());
        internal Conduit<Unit, Unit> Requests { get; } = Conduit.make(Buffer<Unit>.Newest(1));
        internal Conduit<Unit, Unit> FolderRequests { get; } = Conduit.make(Buffer<Unit>.Newest(1));
    }

    private sealed record Planning(Option<Key> Page = default, Option<Quote> Pending = default, Option<Seq<FolderPath>> Folders = default);

    private sealed record Quote(Request Request, Option<DeliveryReading> Result = default);

    private sealed record Request(DeliveryPlan.Selection Selection, DeliveryPlan.Host Host, Seq<(Guid Entry, Option<long> Revision)> Generations,
        Option<LocalDate> Date, long Publication) {
        internal static Request Of(DeliveryPlan.Selection selection, DeliveryPlan.Host host, long revision) {
            OutputCapture capture = selection.Capture;
            bool named = capture.Naming.Exists(static field => field == NameField.Look);
            bool grades = selection.Prints.Exists(print => !selection.Grades.ContainsKey(print.Id))
                && (capture.ExportStMap || capture.Targets.Exists(static target => target.UsesGrade));
            return new(selection with {
                Stack = capture.ExportLut || selection.UsesActiveCamera || grades || named ? selection.Stack : EffectChain.Empty,
                Looks = grades || named ? selection.Looks : LookLibrary.Empty,
                ActiveLook = named ? selection.ActiveLook : None,
            }, host, selection.Pinned.IsSome ? [] : selection.Prints.Map(static print => (print.Id, KeptFrames.Revision(print.Id))).Strict(),
                capture.Naming.Exists(static field => field == NameField.Date) ? Some(DarkroomPlugIn.Today) : None, revision);
        }
    }

    private static readonly ConditionalWeakTable<RhinoDoc, DeliverySession> s_sessions = [];
    private static readonly NamePart s_delivery = NamePart.Create(nameof(DeliveryPlan));

    public static DeliveryReading Idle { get; } = new(None, None, None);
    public Option<DeliveryPlan> Plan { get; init; }
    public Option<FilePath> Writing { get; init; }
    public HashMap<FilePath, Error> Refused { get; init; }
    public Seq<FolderPath> Recent { get; init; }
    private long Revision { get; init; }

    // --- [PLANNING]

    public static StateSource<DeliveryReading> Of(RhinoDoc doc) => s_sessions.GetOrCreateValue(doc).Source;

    internal static Source<Unit> Changed(RhinoDoc doc)
        => HostEvent.Of(s_sessions.GetOrCreateValue(doc).Preview)
            .Distinct(static _ => unit, static state => (state.Page, Result: state.Pending.Bind(static quote => quote.Result), state.Folders)).Signal().Feed;

    internal static IO<Unit> Observe(RhinoDoc doc, StateReading<Option<SessionView>> session) {
        DeliverySession live = s_sessions.GetOrCreateValue(doc);
        IO<Unit> demand = from shown in session.Read
                          let page = shown.Filter(static view => !view.Hidden && view.Panel != PanelState.Closed && view.Panel != PanelState.Collapsed
                              && (view.Tool == PanelInterface.Files || view.Tool == PanelInterface.Views)).Map(static view => view.Tool)
                          from prior in live.Preview.ValueIO
                          from changed in live.Preview.SwapMaybeIO(state => Conversions.Present(state.Page != page,
                              state with { Page = page, Pending = None }))
                          let moved = changed.Page != prior.Page
                          from cancelled in when(moved, live.Requests.Post(unit)).As()
                          from history in when(moved && page == Some(PanelInterface.Files), live.FolderRequests.Post(unit)).As()
                          select unit;
        Ref<Option<Owned<ForkIO<Unit>>>> work = Ref(Option<Owned<ForkIO<Unit>>>.None);
        return from worker in Scopes.Forked(live.Requests.Source.ReduceIO(unit, (_, _) =>
                   live.Preview.ValueIO.Bind(state => state.Pending.Exists(static quote => quote.Result.IsNone)
                       ? Scopes.Replace(work, Scopes.Forked(Quoted(doc, live))).Map(unit) : Scopes.Clear(work)).Map(static _ => Reduced.Continue(unit))))
               from folders in Scopes.Forked(live.FolderRequests.Source.ReduceIO(unit, (_, _) => Folders(live).Map(static _ => Reduced.Continue(unit))))
               from observing in Scopes.Forked(session.Changed.ReduceIO(unit, (_, _) => demand.Map(static _ => Reduced.Continue(unit))))
               from opened in demand
               select unit;
    }

    public static IO<Unit> Refresh(RhinoDoc doc)
        => from session in IO.lift(() => s_sessions.GetOrCreateValue(doc))
           from cleared in session.Preview.SwapIO(static state => state with { Pending = None, Folders = None })
           from changed in session.Source.Write(new Commit<DeliveryReading>(nameof(Plan), static current => current.Active.IsNone
               ? Idle with { Revision = current.Revision + 1 } : current))
           from cancelled in session.Requests.Post(unit)
           from folders in session.FolderRequests.Post(unit)
           select unit;

    public bool AllWritten(DeliveryPlan plan) => !plan.Files.IsEmpty && Plan.Exists(current => current.Key == plan.Key
        && current.Files.Count == plan.Files.Count && current.Files.Zip(plan.Files).ForAll(static pair => pair.First.Receipt.IsSome
            && pair.First.Destination == pair.Second.Destination && pair.First.Identity == pair.Second.Identity));

    internal static IO<Workspace> Displayed(Workspace workspace) {
        DeliverySession live = s_sessions.GetOrCreateValue(workspace.Document);
        return from context in live.Preview.ValueIO
               let demanded = context.Page.Exists(page => page == PanelInterface.Files || workspace.ShowsResults)
               from current in (demanded, workspace.Delivery.Active.IsSome) switch {
                   (false, _) =>
                       from cleared in live.Preview.SwapMaybeIO(state => Conversions.Present(
                           state.Page == context.Page && state.Pending == context.Pending && state.Pending.IsSome, state with { Pending = None }))
                       from stopped in when(context.Pending.IsSome && cleared.Pending.IsNone, live.Requests.Post(unit)).As()
                       select workspace with { Delivery = Idle },
                   (true, true) => IO.pure(workspace with {
                       Delivery = context.Page == Some(PanelInterface.Files)
                           || workspace.Delivery.Plan.Exists(plan => plan.Run.IsSome && plan.Run == workspace.Run.Work.Map(static work => work.Id)) ? workspace.Delivery : Idle,
                   }),
                   (true, false) => from selection in IO.lift(() => DeliveryPlan.Selection.Of(workspace))
                                    from host in DeliveryPlan.Host.Read(workspace.Document, selection.UsesActiveCamera)
                                    let request = Request.Of(selection, host, workspace.Delivery.Revision)
                                    from changed in live.Preview.SwapMaybeIO(state => Conversions.Present(state.Page == context.Page
                                        && !state.Pending.Exists(quote => quote.Request == request), state with { Pending = Some(new Quote(request)) }))
                                    from sent in when(changed.Pending.Exists(quote => quote.Request == request) && context.Pending != changed.Pending,
                                        live.Requests.Post(unit)).As()
                                    from latest in live.Preview.ValueIO
                                    let quote = latest.Pending.Filter(held => held.Request == request).Bind(static held => held.Result)
                                    select workspace with { Delivery = quote.IfNone(Idle) with { Recent = latest.Folders.IfNone([]) } },
               }
               select current;
    }

    private static IO<Unit> Quoted(RhinoDoc doc, DeliverySession live) {
        return live.Preview.ValueIO.Bind(state => state.Pending.Filter(static held => held.Result.IsNone)
            .Match(Some: Produce, None: () => unitIO));

        IO<Unit> Produce(Quote quote)
            => live.Source.Read.Bind(readings => Read(quote.Request, readings.Head.IfNone(Idle)))
                .Bind(reported => live.Preview.SwapMaybeIO(current =>
                    Conversions.Present(current.Pending.Exists(held => ReferenceEquals(held, quote)),
                        current with { Pending = Some(quote with { Result = Some(reported) }) }))).Map(unit);

        IO<DeliveryReading> Read(Request request, DeliveryReading reading)
            => request.Selection.Prints.IsEmpty && !request.Selection.Capture.ExportLut && !request.Selection.Capture.ExportStMap
                ? IO.pure(Idle)
                : request.Selection.Build(doc, Some(request.Host), request.Date).Try().runFin.As().Bind(result => result.Match(
                    Succ: plan => IO.pure((reading.Plan.Exists(prior => prior.Key == plan.Key) ? reading : Idle) with {
                        Plan = Some(plan),
                        Folder = Some(plan.Folder),
                    }),
                    Fail: static error => error.IsCancellation || error.Is(Errors.Cancelled)
                        ? IO.fail<DeliveryReading>(error) : IO.pure(Idle with { Failure = Some(error) })));
    }

    private static IO<Unit> Folders(DeliverySession live)
        => from current in live.Preview.ValueIO
           from refreshed in when(current.Page == Some(PanelInterface.Files) && current.Folders.IsNone,
               from found in DeliveryReceipt.Folders
                   | @catch(static error => !error.IsCancellation && !error.Is(Errors.Cancelled),
                       static error => IO.lift(() => Session.Failed(error)).Map(Seq<FolderPath>()))
               from available in live.Preview.SwapIO(state => state with { Folders = Some((state.Folders.IfNone([]) + found).Distinct().Strict()) })
               select unit).As()
           select unit;

    // --- [DELIVERY]

    public static IO<Unit> Deliver(RhinoDoc doc, DeliveryPlan plan)
        => from queue in ViewList.Read(doc)
           from source in plan.Run.Traverse(id => QueueRun.Reading.State(doc).Read.Bind(run => IO.lift(run.Work.Filter(work => work.Id == id)
               .ToFin(Fault.Of(FinishingReason.Missing, id)).Map(static work => work.Entries)))).As()
           from current in LookLibrary.ReadWithGrade(doc)
           from valid in DeliveryPlan.Verify(doc, plan, queue with { Entries = source.IfNone(queue.Entries) }, current.Looks, current.Grade.ActiveLook, current.Grade.Stack)
           from final in Publish(doc, plan)
           from told in Reported(doc, final)
           select unit;

    internal static IO<Unit> Reported(RhinoDoc doc, DeliveryPlan final)
        => from shown in FinishingPanel.Interface.Show(doc)
           from told in shown.Session.Tell(new Toast(Wording.Write(LocalText.Culture, "Files.WroteToast",
               ("count", final.Files.Count), ("folder", final.Folder.To()))) {
               Action = Some((Wording.Write(LocalText.Culture, "Files.ShowInFinder"),
                   FileViewer.Reveal(final.Files.Map(static file => file.Destination)))),
           })
           select unit;

    internal static IO<DeliveryPlan> Publish(RhinoDoc doc, DeliveryPlan plan, Option<Func<FilePath, long, IO<Unit>>> onWritten = default)
        => (from valid in IO.lift(Fault.Unless(!plan.Files.IsEmpty, FinishingReason.NoActiveEntries, plan.Folder))
            from gate in IO.lift(() => s_sessions.GetOrCreateValue(doc).Gate)
            from permit in Scopes.Acquired(IO.liftVAsync(env => gate.Writer.WriteAsync(unit, env.Token).ToUnit()),
                _ => IO.lift(() => ignore(gate.Reader.TryRead(out _))))
            from journal in DeliveryReceipt.Located(plan.Key)
            let address = new FolderAddress(plan.Folder, Owner: FolderOwner.Caller)
            from files in FilePublication.Serialized(address, s_delivery,
                from previous in FilePublication.Read(journal, DeliveryReceipt.Codec)
                from placed in plan.Placed(previous)
                from published in address.Use(IO.lift(static () => DarkroomPlugIn.Now),
                    store => Sending(doc, store, journal, placed, previous, onWritten))
                select published)
            select files).Bracket();

    private static IO<DeliveryPlan> Sending(RhinoDoc doc, Rasm.Storage.Store store, FilePath journal, DeliveryPlan plan,
        Option<DeliveryReceipt> previous, Option<Func<FilePath, long, IO<Unit>>> onWritten) {
        string stage = plan.Key.ToString("N");
        Option<Precondition> condition = Conversions.Present<Precondition>(!plan.Capture.Overwrite, new Precondition.Absent());
        DeliveryReceipt receipt = previous.IfNone(() => new DeliveryReceipt(plan.Files.Map(static file => file.Destination),
            plan.Files.Choose(static file => file.Receipt), None));
        StateSource<DeliveryReading> stateSource = Of(doc);
        return from existing in receipt.Resume(store, stage, condition)
               from resumed in FilePublication.Write(journal, existing, DeliveryReceipt.Codec)
               from result in ((from started in Changed(doc, plan.Measured(existing.Written), Some((existing.Written.Count, plan.Files.Count)))
                                from outcome in Work(existing)
                                from accepted in outcome.Failures switch {
                                    [] => IO.pure(unit),
                                    [var one] => IO.fail<Unit>(one),
                                    var many => IO.fail<Unit>(Error.Many(many)),
                                }
                                from free in DeliveryPlan.Space(plan.Folder)
                                let final = (plan with { FreeBytes = free }).Measured(outcome.Progress.Written)
                                from finished in Changed(doc, final, None)
                                select final)
                   | @catch(Recoverable,
                       error => FilePublication.Read(journal, DeliveryReceipt.Codec)
                           .Bind(found => Changed(doc, plan.Measured(found.IfNone(existing).Written), None, Some(error)))
                           .Bind(_ => IO.fail<DeliveryPlan>(error))))
                   .Ensuring(stateSource.Write(new Commit<DeliveryReading>(nameof(Active), static current => current.Active.IsNone ? current
                       : current with { Active = None, Writing = None, Revision = current.Revision + 1 })))
               select result;

        IO<(DeliveryReceipt Progress, Seq<Error> Failures)> Work(DeliveryReceipt held) {
            HashMap<string, FileReceipt> completed = held.Indexed;
            Seq<PlannedFile> missing = plan.Files.Filter(file => !plan.Folder.RelativeKey(file.Destination).ToOption().Exists(completed.ContainsKey));
            Seq<IGrouping<KeptGeneration, PlannedFile.Print>> prints = toSeq(missing.OfType<PlannedFile.Print>().GroupBy(static print => print.Source));
            return prints.FoldM((Progress: held, Failures: Seq<Error>()), (state, frame) =>
                    Printed(state, frame.Key, toSeq(frame)))
                .Bind(printed => toSeq(missing.OfType<PlannedFile.Auxiliary>()).FoldM(printed, (state, file) =>
                    Write(state, file.Destination, IO.pure<BlobSource>(new BlobSource.Writer(stream => file.Encoded(doc, plan, stream))))));
        }

        IO<(DeliveryReceipt Progress, Seq<Error> Failures)> Printed((DeliveryReceipt Progress, Seq<Error> Failures) state,
            KeptGeneration frame, Seq<PlannedFile.Print> prints)
            => KeptFrames.Reading(doc, frame, KeptSize.Print, print => prints.FoldM(state, (progress, file) => Write(progress, file.Destination, IO.lift(plan.Grade(file).Bind(grade =>
                    file.Output.Source(print with { Time = print.Time || file.LegacyTime }, grade, file.Resolution))))).As())
               | @catch(Recoverable, error => Failed(state, prints.Map(static file => file.Destination), error));

        IO<(DeliveryReceipt Progress, Seq<Error> Failures)> Failed((DeliveryReceipt Progress, Seq<Error> Failures) state, Seq<FilePath> paths, Error error)
            => from journaled in FilePublication.Read(journal, DeliveryReceipt.Codec)
               let current = journaled.IfNone(state.Progress)
               from safe in IO.lift(current.Pending.Exists(static pending => pending.State is not StageState.Prepared) ? Fin.Fail<Unit>(error) : unit)
               let written = current.Indexed
               from failed in stateSource.Write(new Commit<DeliveryReading>(nameof(Refused), reading => reading with {
                   Writing = None,
                   Refused = reading.Refused.AddOrUpdateRange(paths
                       .Filter(path => !plan.Folder.RelativeKey(path).ToOption().Exists(written.ContainsKey))
                       .Map(path => (path, error))),
               }))
               select (current, state.Failures.Add(error));

        static bool Recoverable(Error error) => !error.Is(Errors.Cancelled) && !error.IsCancellation && !StorageReason.Fenced.IsCauseOf(error);

        IO<(DeliveryReceipt Progress, Seq<Error> Failures)> Write((DeliveryReceipt Progress, Seq<Error> Failures) state,
            FilePath path, IO<BlobSource> prepare)
            => (from key in IO.lift(plan.Folder.RelativeKey(path))
                from source in prepare
                from writing in stateSource.Write(new Commit<DeliveryReading>(nameof(Writing), current => current with { Writing = Some(path) }))
                let held = state.Progress
                from committed in StagedSet.Publish(store, Guid.CreateVersion7(), stage, [new StagedItem(key, source)], DigestKind.Xxh128,
                    Some<Func<StageManifest, IO<Unit>>>(manifest => FilePublication.Write(journal, held with { Pending = Some(manifest) }, DeliveryReceipt.Codec)),
                    condition)
                from written in IO.lift(committed.Receipts.Head.ToFin(Fault.Of(StorageReason.Corrupt, path)))
                let next = held with { Pending = None, Written = held.Written.Filter(receipt => !string.Equals(receipt.Key, written.Key, StringComparison.Ordinal)).Add(written) }
                from saved in FilePublication.Write(journal, next, DeliveryReceipt.Codec)
                from reported in stateSource.Write(new Commit<DeliveryReading>(nameof(Plan), current => current with {
                    Writing = None,
                    Active = Some((next.Written.Count, plan.Files.Count)),
                    Plan = Some(plan.Measured(next.Written)),
                }))
                from callbacks in onWritten.Traverse(report => report(path, written.ByteCount)).As()
                select (Progress: next, state.Failures))
               | @catch(Recoverable, error => Failed(state, [path], error));
    }

    private static IO<Unit> Changed(RhinoDoc doc, DeliveryPlan plan, Option<(int Done, int Total)> active, Option<Error> failure = default) {
        DeliverySession live = s_sessions.GetOrCreateValue(doc);
        return from recent in when(active.IsNone && plan.Files.Exists(static file => file.Receipt.IsSome),
                   live.Preview.SwapIO(state => state with {
                       Folders = state.Folders.Map(folders =>
                       plan.Folder.Cons(folders.Filter(folder => folder != plan.Folder)).Strict())
                   }).Map(unit)).As()
               from changed in live.Source.Write(new Commit<DeliveryReading>(nameof(DeliveryPlan), current =>
                   new DeliveryReading(active, Some(plan.Folder), failure) {
                       Plan = Some(plan), Revision = active.IsNone ? current.Revision + 1 : current.Revision,
                       Refused = failure.IsSome && current.Plan.Exists(prior => prior.Key == plan.Key) ? current.Refused : [],
                   }))
               select unit;
    }
}
