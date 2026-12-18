using System.Collections.Concurrent;
using Grasshopper2.Components.Standard;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Extensions;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Special;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Documents;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SolutionReport(SolutionId Id, SolutionPhase Phase, NodaTime.Duration Age, Seq<(IDocumentObject Object, Message Message)> Messages) {
    public Fin<SolutionReport> Valid {
        get {
            Seq<Error> errors = Messages.Filter(static row => row.Message.Level is MessageLevel.Error)
                .Map(static row => (Error)Fault.Of(RhinoReason.Unfinished,
                    (Conversions.Present(row.Object.DisplayName).IfNone(row.Object.Nomen.Name), row.Message.Text),
                    inner: Conversions.Present(row.Message.Info).Map(static info => Error.New(info))))
                .Strict();
            return Phase is SolutionPhase.Completed && errors.IsEmpty
                ? this
                : Fault.Of(RhinoReason.Unfinished, (Id, Phase), inner: errors.IsEmpty ? None : Some(Error.Many(errors)));
        }
    }

    internal static SolutionReport Of(Solution solution)
        => new(solution.Id, solution.Phase, solution.Age.ToDuration(), toSeq(
            from member in solution.Document.Objects.Forwards
            where member.State is { RelevantId: var relevant } && relevant <= solution.Id
            from message in member.IterateOverAllMessages()
            select (Object: member, Message: message)).Strict());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Solutions {
    private static readonly Lock s_gate = new();
    private static readonly Ref<(int Depth, bool Prior, Seq<Document> Documents)> s_pause = Ref((Depth: 0, Prior: false, Documents: Seq<Document>()));

    internal static void Schedule(Document? document)
        => Optional(document).Filter(static doc => doc.State is DocumentState.Active && SolutionServer.EnableSolutions)
            .Iter(static doc => _ = doc.Solution.Start());

    public static IO<SolutionReport> Solve(Document document, SolutionMode mode = SolutionMode.Regular)
        => (from caller in cancelToken
            from source in use(() => CancellationTokenSource.CreateLinkedTokenSource(caller))
            let token = source.Token
            from faults in IO.lift(static () => new ConcurrentQueue<Error>())
            from watched in HostEvent.Of<SolutionExceptionEventArgs>(handler => document.Solution.SolutionFaulted += handler, handler => document.Solution.SolutionFaulted -= handler)
                .Choose(args => Conversions.Present(args.Solution.Token == token, Error.New(args.Exception)))
                .Subscribe(faults.Enqueue)
            from started in (document.State is DocumentState.Inert
                    ? IO.lift(() => document.Solution.StartWait(source, mode))
                    : IO.liftAsync(() => document.Solution.Start(source, mode)))
                .Map(static solution => Optional(solution))
                | @catch(static error => error.Is(Errors.Cancelled), static _ => IO.pure(Option<Solution>.None))
            from stopped in IO.lift(Error () => caller.IsCancellationRequested ? Errors.Cancelled
                : Fault.Of(SolutionServer.EnableSolutions ? RhinoReason.Taken : RhinoReason.Declined, (document.Identity, mode)))
            from report in IO.lift(Reported(started.ValueUnsafe(), [.. faults], stopped, caller.IsCancellationRequested, token))
            select report).Bracket();

    private static Fin<SolutionReport> Reported(Solution? solution, Seq<Error> errors, Error stopped, bool cancelled, CancellationToken token) {
        Error Combined(Error error) => errors.IsEmpty ? error : Error.Many(errors.Add(error));

        return solution switch {
            null => Combined(stopped),
            _ when solution.Token != token => Fault.Of(RhinoReason.Taken, solution.Id),
            _ when cancelled => Errors.Cancelled,
            { Phase: SolutionPhase.Cancelled } when errors.IsEmpty => stopped,
            { Phase: SolutionPhase.Completed } when errors.IsEmpty => SolutionReport.Of(solution),
            _ => SolutionReport.Of(solution).Valid.Match<Fin<SolutionReport>>(Succ: _ => Error.Many(errors), Fail: error => Combined(error)),
        };
    }

    public static IO<(Map<string, ITree> Outputs, SolutionReport Report)> Evaluate(Document document, Map<string, ITree> inputs) {
        static Fin<Seq<(string Name, IParameter Parameter)>> Ports(IDocumentObject?[] members, Func<int, IParameter> parameter)
            => Conversions.Unique(toSeq(members.Index())
                .Choose(slot => Optional(slot.Item).Map(member => (Name: member.UserName, Parameter: parameter(slot.Index))))
                .Strict(), static port => port.Name, StringComparer.Ordinal);

        return (from inner in use(() => GrasshopperIO.IO.Duplicate(document), static held => held.Close())
                from host in use(static () => Document.NewInertDocument(), static held => held.Close())
                from cluster in DocumentEdit.Added(host, new Cluster { InnerDocument = inner, RelayMessages = true })
                from boundary in IO.lift(() => {
                    cluster.EnsureMaps(out Listen[] listens, out Shout[] shouts);
                    return (Ports(listens, cluster.Parameters.Input), Ports(shouts, cluster.Parameters.Output))
                        .Apply(static (inlets, outlets) => (Inputs: toHashMap(inlets), Outputs: outlets)).As();
                })
                from fed in IO.lift(inputs.ToSeq().Traverse(input => boundary.Inputs.Find(input.Key)
                    .ToFin(Fault.Of(RhinoReason.Missing, input.Key))
                    .Map(parameter => (Parameter: parameter, Tree: input.Value))).As())
                from assigned in IO.lift(() => fed.Iter(static input => input.Parameter.PersistentDataWeak = input.Tree))
                from report in Solve(host, SolutionMode.Headless)
                select (toMap(boundary.Outputs.Choose(static output => Optional(output.Parameter.State?.Data?.Tree()).Map(tree => (output.Name, tree)))), report))
            .Bracket();
    }

    public static IO<T> Paused<T>(Seq<Document> documents, IO<T> body)
        => (from tracked in IO.lift(() => documents.Distinct().Strict())
            from paused in Scopes.Acquired(
                IO.lift(() => {
                    lock (s_gate) {
                        _ = atomic(() => s_pause.Swap(held => held.Depth is 0
                            ? (1, SolutionServer.EnableSolutions, tracked)
                            : (held.Depth + 1, held.Prior, (held.Documents + tracked).Distinct().Strict())));
                        SolutionServer.EnableSolutions = false;
                        return unit;
                    }
                }),
                static _ => IO.lift(static Seq<Document> () => {
                    lock (s_gate) {
                        (int Depth, bool Prior, Seq<Document> Documents) prior = atomic(static () => {
                            (int Depth, bool Prior, Seq<Document> Documents) held = s_pause.Value;
                            s_pause.Value = held.Depth <= 1 ? (0, false, Seq<Document>()) : (held.Depth - 1, held.Prior, held.Documents);
                            return held;
                        });
                        return prior.Depth <= 1
                            ? ignore(SolutionServer.EnableSolutions = prior.Prior).Return(prior.Prior ? prior.Documents : Seq<Document>())
                            : [];
                    }
                }).Bind(static held => Calls.Each(held.Map(static document => IO.lift(() => Schedule(document)))).Map(unit)))
            from stopped in IO.lift(() => tracked.Iter(static document => document.Solution.Stop()))
            from value in body
            select value).Bracket();

    public static HostEvent<SolutionReport> Finished(Document document)
        => HostEvent.Of<SolutionEventArgs>(handler => document.Solution.SolutionStopped += handler, handler => document.Solution.SolutionStopped -= handler)
            .Choose(static args => Some(SolutionReport.Of(args.Solution)));
}
