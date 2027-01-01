using System.Runtime.CompilerServices;
using System.Threading.Channels;
using Darkroom.Queue;
using Rasm.Editing;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Events;
using Rasm.Skia.Panels;
using Rasm.Skia.Sessions;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;

namespace Darkroom.Output.Delivery;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record DeliveryReading(Option<(int Done, int Total)> Active, Option<Error> Failure) {
    private sealed record Quote(DeliveryRequest Request, Seq<Option<long>> Kept, long Revision);

    private sealed record Preview(Option<Key> Page = default, Option<Seq<FolderPath>> Folders = default, Option<Quote> Quote = default) {
        internal Option<DeliveryReading> Result { get; init; }
    }

    private sealed class DeliverySession {
        internal Channel<Unit> Gate { get; } = Channel.CreateBounded<Unit>(1);
        internal StateSource<DeliveryReading> Source { get; } = StateSource.Held(Idle);
        internal Atom<Preview> Preview { get; } = Atom(new Preview());
    }

    private static readonly ConditionalWeakTable<RhinoDoc, DeliverySession> s_sessions = [];

    public static DeliveryReading Idle { get; } = new(None, None);

    public Option<DeliveryPlan> Plan { get; init; }
    public Option<FilePath> Writing { get; init; }
    public HashMap<FilePath, Error> Refused { get; init; }
    public HashMap<FilePath, Seq<string>> Lacking { get; init; }
    public Seq<FolderPath> Recent { get; init; }
    private long Revision { get; init; }

    internal Option<DeliveryPlan> Pending => Plan.Filter(plan => Active.IsNone && !plan.Unwritten.IsEmpty);

    // --- [PLANNING]

    public static StateSource<DeliveryReading> Of(RhinoDoc doc) => s_sessions.GetOrCreateValue(doc).Source;

    internal static Source<Unit> Changed(RhinoDoc doc)
        => HostEvent.Of(s_sessions.GetOrCreateValue(doc).Preview)
            .Distinct(static _ => unit, static state => (state.Page, state.Result, state.Folders)).Signal().Feed;

    internal static IO<Unit> Observe(RhinoDoc doc, StateReading<Option<SessionView>> session) {
        DeliverySession live = s_sessions.GetOrCreateValue(doc);
        IO<Unit> demand = from shown in session.Read
                          let page = shown.Filter(static view => !view.Hidden && view.Panel != PanelState.Closed && view.Panel != PanelState.Collapsed
                              && (view.Tool == PanelInterface.Files || view.Tool == PanelInterface.Views)).Map(static view => view.Tool)
                          from changed in live.Preview.SwapMaybeIO(state => Conversions.Present(state.Page != page, new Preview(page, state.Folders)))
                          select unit;
        return Scopes.Released(live.Preview.SwapIO(static state => new Preview(Folders: state.Folders)).Map(unit))
            >> HostEvent.Of(live.Preview).Distinct(static _ => unit, static state => (state.Page, state.Quote, state.Folders.IsNone))
                .Within(_ => Answered(live), Rasm.RhinoCommon.Events.Delivery.Latest)
            >> HostEvent.Of(session.Changed).Within(_ => demand)
            >> demand;
    }

    public static IO<Unit> Refresh(RhinoDoc doc)
        => from session in IO.lift(() => s_sessions.GetOrCreateValue(doc))
           from cleared in session.Preview.SwapIO(static state => new Preview(state.Page))
           from changed in session.Source.Write(new Commit<DeliveryReading>(nameof(Plan), static current => current.Active.IsNone
               ? Idle with { Revision = current.Revision + 1 } : current))
           select unit;

    internal static IO<Workspace> Displayed(Workspace workspace) {
        DeliverySession live = s_sessions.GetOrCreateValue(workspace.Document);
        return live.Preview.ValueIO.Bind(Shown);

        IO<Workspace> Shown(Preview shown)
            => (shown.Page.Exists(page => page == PanelInterface.Files || workspace.ShowsResults), workspace.Delivery.Active.IsSome) switch {
                (false, _) => Asked(shown, None).Map(_ => workspace with { Delivery = Idle }),
                (true, true) => IO.pure(shown.Page == Some(PanelInterface.Files)
                    || workspace.Delivery.Plan.Bind(static plan => plan.Request.Run).Exists(run => workspace.Run.Work.Exists(work => work.Id == run))
                        ? workspace : workspace with { Delivery = Idle }),
                (true, false) => from request in DeliveryRequest.Of(workspace)
                                 from held in Asked(shown, new Quote(request,
                                     request.Run.IsSome ? [] : request.Views.Map(static view => KeptFrames.Revision(view.Entry.Id)).Strict(), workspace.Delivery.Revision))
                                 select workspace with { Delivery = held.Result.IfNone(Idle) with { Recent = held.Folders.IfNone([]) } },
            };

        IO<Preview> Asked(Preview shown, Option<Quote> next)
            => live.Preview.SwapMaybeIO(state => Conversions.Present(state.Page == shown.Page && state.Quote == shown.Quote && state.Quote != next,
                new Preview(state.Page, state.Folders, next)));
    }

    public bool AllWritten(DeliveryPlan plan)
        => !plan.Files.IsEmpty && Plan.Exists(current => current.Key == plan.Key && current.Unwritten.IsEmpty);

    private static IO<Unit> Answered(DeliverySession live) {
        return from asked in live.Preview.ValueIO
               from answered in asked.Quote.Filter(_ => asked.Result.IsNone).Traverse(Answer).As()
               from listed in when(asked.Page == Some(PanelInterface.Files) && asked.Folders.IsNone, DeliveryJournals.Folders.Bind(found =>
                   live.Preview.SwapMaybeIO(state => Conversions.Present(state.Page == asked.Page && state.Quote == asked.Quote && state.Folders.IsNone,
                       state with { Folders = Some(found) })).Map(unit))).As()
               select unit;

        IO<Unit> Answer(Quote quote)
            => from readings in live.Source.Read
               let reading = readings.Head.IfNone(Idle)
               from result in quote.Request.IsEmpty ? IO.pure(Idle)
                   : DeliveryPlan.Of(quote.Request).Map(plan => (reading.Plan.Exists(prior => prior.Key == plan.Key) ? reading : Idle) with { Plan = Some(plan) })
                       | @catch(RhinoResults.NotCancelled, static error => IO.pure(Idle with { Failure = Some(error) }))
               from told in live.Preview.SwapMaybeIO(state => Conversions.Present(state.Quote.Exists(held => ReferenceEquals(held, quote)),
                   state with { Result = Some(result) }))
               select unit;
    }

    // --- [DELIVERY]

    public static IO<Unit> Deliver(RhinoDoc doc, DeliveryPlan plan)
        => from workspace in Workspace.Read(doc)
           from request in plan.Request.Again(workspace)
           from same in IO.lift(Fault.Unless(request == plan.Request, RhinoReason.Mismatched, nameof(DeliveryPlan)))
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

    internal static IO<DeliveryPlan> Publish(RhinoDoc doc, DeliveryPlan plan)
        => IO.lift(Fault.Unless(!plan.Files.IsEmpty, FinishingReason.NoActiveEntries, plan.Folder))
            .Bind(_ => Scopes.Serialized(s_sessions.GetOrCreateValue(doc).Gate, DeliveryJournals.Of(plan.Key).Bind(journal =>
                PublicationRun.Open(journal, plan.Folder, plan.Capture.Output.Mode, IO.lift(static () => DarkroomPlugIn.Now), plan.Named,
                    run => Written(doc, plan.At(run.Journal), run))).Bracket()));

    private static IO<DeliveryPlan> Written(RhinoDoc doc, DeliveryPlan plan, PublicationRun run) {
        StateSource<DeliveryReading> source = Of(doc);
        Seq<PlannedFile> missing = plan.Unwritten.Strict();
        return ((from started in Told(doc, plan, active: true)
                 from prints in toSeq(missing.OfType<PlannedFile.Print>().GroupBy(static print => print.Source).Select(static frame => toSeq(frame).Strict())).MapM(Frame)
                 from companions in toSeq(missing.OfType<PlannedFile.Auxiliary>()).MapM(file => Write(file, fun((Stream stream) => file.Encoded(doc, plan, stream))))
                 from accepted in (prints + companions).Flatten().Strict() switch {
                     [] => unitIO,
                     [var one] => IO.fail<Unit>(one),
                     var many => IO.fail<Unit>(Error.Many(many)),
                 }
                 from free in plan.Folder.FreeBytes
                 let final = plan.At(run.Journal) with { FreeBytes = free }
                 from finished in Told(doc, final)
                 select final)
                | @catch(Recoverable, error => Told(doc, plan.At(run.Journal), failure: error).Bind(_ => IO.fail<DeliveryPlan>(error))))
            .Ensuring(source.Write(new Commit<DeliveryReading>(nameof(Active), static current => current.Active.IsNone ? current
                : current with { Active = None, Writing = None, Revision = current.Revision + 1 })));

        IO<Seq<Error>> Frame(Seq<PlannedFile.Print> files)
            => Tried(files.Map(static file => file.Destination), plan.Reading(doc, files[0].Source, print => files.MapM(file =>
                Write(file, plan.Grade(file).Bind(grade => file.Output.Encoder(print with {
                    Noted = Some<Func<Error, IO<Unit>>>(error => source.Write(new Commit<DeliveryReading>(nameof(Lacking), current => current with {
                        Lacking = current.Lacking.AddOrUpdate(file.Destination, held => held.Add(error.Message).Distinct().Strict(), [error.Message]),
                    }))),
                }, grade, Some(file.Resolution))))).Map(static failures => failures.Flatten().Strict())));

        IO<Seq<Error>> Write(PlannedFile file, Fin<Func<Stream, IO<Unit>>> prepared)
            => Tried([file.Destination],
                from encode in IO.lift(prepared)
                from writing in source.Write(new Commit<DeliveryReading>(nameof(Writing), current => current with { Writing = Some(file.Destination) }))
                from receipt in run.Write(file.Destination, new BlobSource.Writer(encode))
                from reported in source.Write(new Commit<DeliveryReading>(nameof(Plan), current => current with {
                    Writing = None,
                    Active = Some((run.Journal.Written.Count, plan.Files.Count)),
                    Plan = Some(plan.At(run.Journal)),
                }))
                select Seq<Error>());

        IO<Seq<Error>> Tried(Seq<FilePath> paths, IO<Seq<Error>> work)
            => work | @catch(Recoverable, error => source.Write(new Commit<DeliveryReading>(nameof(Refused), current => current with {
                Writing = None,
                Refused = current.Refused.AddOrUpdateRange(plan.At(run.Journal).Unwritten.Map(static file => file.Destination)
                    .Intersect(paths).Select(path => (path, error))),
            })).Map(_ => Seq(error)));

        static bool Recoverable(Error error) => RhinoResults.NotCancelled(error) && !StorageReason.Fenced.IsCauseOf(error);
    }

    private static IO<Unit> Told(RhinoDoc doc, DeliveryPlan plan, bool active = false, Option<Error> failure = default) {
        DeliverySession live = s_sessions.GetOrCreateValue(doc);
        Seq<FilePath> written = plan.Files.Filter(static file => file.Receipt.IsSome).Map(static file => file.Destination).Strict();
        return from recent in when(!active && !written.IsEmpty, live.Preview.SwapIO(state => state with {
            Folders = state.Folders.Map(folders => plan.Folder.Cons(folders.Filter(folder => folder != plan.Folder)).Strict()),
        }).Map(unit)).As()
               from changed in live.Source.Write(new Commit<DeliveryReading>(nameof(DeliveryPlan), current => {
                   bool same = current.Plan.Exists(prior => prior.Key == plan.Key);
                   return new DeliveryReading(Conversions.Present(active, (written.Count, plan.Files.Count)), failure) {
                       Plan = Some(plan), Revision = active ? current.Revision : current.Revision + 1,
                       Refused = same && failure.IsSome ? current.Refused : [],
                       Lacking = !same ? [] : active ? current.Lacking.Intersect(written) : current.Lacking,
                   };
               }))
               select unit;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class DeliveryJournals {
    private static readonly FileExtension s_json = FileExtension.Create(".json");
    private static readonly NamePart s_deliveries = NamePart.Create("Deliveries");

    internal static IO<Seq<FolderPath>> Folders
        => from files in Files
           from journals in toSeq(files.OrderByDescending(static file => File.GetLastWriteTimeUtc(file.To()))).MapM(Opened)
           select journals.Somes().Filter(static journal => !journal.Written.IsEmpty)
               .Choose(static journal => journal.Paths.Head.Map(static path => path.Folder)).Distinct().Strict();

    internal static IO<long> Bytes => Files.Map(static files => files.Sum(static file => new FileInfo(file.To()).Length));

    internal static IO<Unit> Clear
        => Files.Bind(static files => files.IterM(static file => Opened(file).Bind(journal =>
            unless(journal.Exists(static held => held.Pending.IsSome), IO.lift(() => File.Delete(file.To()))).As())));

    internal static IO<FilePath> Of(Guid key) => Folder.Bind(folder => IO.lift(NamePart.From(key.ToString("N")).Map(name => folder[name, s_json])));

    internal static IO<Seq<FileReceipt>> Standing(FolderPath folder, Seq<FileReceipt> receipts)
        => receipts.IsEmpty ? IO.pure(receipts) : new FolderAddress(folder, Owner: FolderOwner.Caller).Use(IO.lift(static () => DarkroomPlugIn.Now),
            store => FileReceipt.Standing(store, receipts));

    private static IO<FolderPath> Folder => QueueSettings.Read.Bind(static settings => settings.Location(s_deliveries));
    private static IO<Seq<FilePath>> Files => Folder.Bind(static folder => folder.Files([s_json]));

    private static IO<Option<PublicationJournal>> Opened(FilePath file)
        => FilePublication.Read(file, PublicationJournal.Codec)
           | @catch(RhinoResults.Refused,
               static error => IO.lift(() => Session.Failed(error)).Map(static _ => Option<PublicationJournal>.None));
}
