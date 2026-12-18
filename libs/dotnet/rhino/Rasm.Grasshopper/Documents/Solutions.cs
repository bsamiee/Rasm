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
    private static readonly Atom<(int Depth, bool Prior, Seq<SolutionServer> Servers)> s_pause = Atom((Depth: 0, Prior: false, Servers: Seq<SolutionServer>()));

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
        => (from servers in IO.lift(() => documents.Map(static document => document.Solution).Distinct().Strict())
            from pause in IO.lift(() => {
                lock (s_gate) {
                    _ = s_pause.Swap(held => held.Depth is 0
                        ? (1, SolutionServer.EnableSolutions, servers)
                        : (held.Depth + 1, held.Prior, (held.Servers + servers).Distinct().Strict()));
                    SolutionServer.EnableSolutions = false;
                }
            })
            from resume in Scopes.Released(IO.lift(static () => {
                lock (s_gate) {
                    (int Depth, bool Prior, Seq<SolutionServer> Servers) released = s_pause.Swap(static held => held with { Depth = held.Depth - 1 });
                    bool resumed = released is (0, true, _);
                    SolutionServer.EnableSolutions = resumed;
                    return resumed ? released.Servers : [];
                }
            }).Bind(static stopped => Calls.Each(stopped.Map(static server => IO.lift(() => ignore(server.Start())))).Map(unit)))
            from stopped in IO.lift(() => servers.Iter(static server => server.Stop()))
            from value in body
            select value).Bracket();

    public static HostEvent<SolutionReport> Finished(Document document)
        => HostEvent.Of<SolutionEventArgs>(handler => document.Solution.SolutionStopped += handler, handler => document.Solution.SolutionStopped -= handler)
            .Choose(static args => Some(SolutionReport.Of(args.Solution)));
}
