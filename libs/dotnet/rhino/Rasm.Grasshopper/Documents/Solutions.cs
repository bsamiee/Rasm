using Grasshopper2.Components.Standard;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Extensions;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Special;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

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
    public static IO<SolutionReport> Solve(Document document, SolutionMode mode = SolutionMode.Regular)
        => (from caller in cancelToken
            from source in use(() => CancellationTokenSource.CreateLinkedTokenSource(caller))
            let token = source.Token
            from faults in atomIO(Seq<Error>())
            from watched in HostEvent.Of<SolutionExceptionEventArgs>(handler => document.Solution.SolutionFaulted += handler, handler => document.Solution.SolutionFaulted -= handler)
                .Subscribe(args => ignore(faults.Swap(errors => args.Solution.Token == token ? errors.Add(Error.New(args.Exception)) : errors)))
            from started in (document.State is DocumentState.Inert
                    ? IO.lift(() => document.Solution.StartWait(source, mode))
                    : IO.liftAsync(() => document.Solution.Start(source, mode)))
                .Map(static solution => Optional(solution))
                | @catch(static error => error.Is(Errors.Cancelled), static _ => IO.pure(Option<Solution>.None))
            from report in IO.lift(() => {
                Seq<Error> errors = faults.Value;
                Error stopped = caller.IsCancellationRequested ? Errors.Cancelled
                    : Fault.Of(SolutionServer.EnableSolutions ? RhinoReason.Taken : RhinoReason.Declined, (document.Identity, mode));
                return started.Match(
                    Some: Fin<SolutionReport> (Solution solution) => solution switch {
                        _ when solution.Token != token => Fault.Of(RhinoReason.Taken, solution.Id),
                        _ when caller.IsCancellationRequested => Errors.Cancelled,
                        { Phase: SolutionPhase.Cancelled } when errors.IsEmpty => stopped,
                        { Phase: SolutionPhase.Completed } when errors.IsEmpty => SolutionReport.Of(solution),
                        _ => SolutionReport.Of(solution).Valid.Match(
                            Succ: _ => Fin.Fail<SolutionReport>(Error.Many(errors)),
                            Fail: error => Fin.Fail<SolutionReport>(errors.IsEmpty ? error : Error.Many(errors.Add(error)))),
                    },
                    None: () => Fin.Fail<SolutionReport>(errors.IsEmpty ? stopped : Error.Many(errors.Add(stopped))));
            })
            select report).Bracket();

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
            from prior in IO.lift(static () => SolutionServer.EnableSolutions)
            from resume in Products.Released(IO.lift(() => { SolutionServer.EnableSolutions = prior; })
                >> when(prior, Products.Each(servers.Map(static server => IO.lift(() => ignore(server.Start())))).Map(unit)).As())
            from pause in IO.lift(() => { SolutionServer.EnableSolutions = false; })
            from stopped in IO.lift(() => servers.Iter(static server => server.Stop()))
            from value in body
            select value).Bracket();

    public static HostEvent<SolutionReport> Finished(Document document)
        => HostEvent.Of<SolutionEventArgs>(handler => document.Solution.SolutionStopped += handler, handler => document.Solution.SolutionStopped -= handler)
            .Choose(static args => Some(SolutionReport.Of(args.Solution)));
}
