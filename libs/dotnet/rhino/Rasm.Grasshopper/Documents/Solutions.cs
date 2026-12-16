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
    public Fin<SolutionReport> Valid
        => (Phase, Errors: Messages
                .Filter(static row => row.Message.Level is MessageLevel.Error)
                .Map(static row => (Error)Fault.Of(
                    RhinoReason.Unfinished,
                    (Conversions.Present(row.Object.DisplayName).IfNone(row.Object.Nomen.Name), row.Message.Text),
                    inner: Conversions.Present(row.Message.Info).Map(static info => Error.New(info))))
                .Strict()) switch {
                    (SolutionPhase.Completed, { IsEmpty: true }) => this,
                    (var phase, var errors) => Fault.Of(RhinoReason.Unfinished, (Id, phase), inner: errors.IsEmpty ? None : Some(Error.Many(errors))),
                };

    internal static SolutionReport Of(Solution solution)
        => new(solution.Id, solution.Phase, solution.Age.ToDuration(), toSeq(
            from member in solution.Document.Objects.Forwards
            where member.State is { RelevantId: var relevant } && relevant <= solution.Id
            from message in member.IterateOverAllMessages()
            select (Object: member, Message: message)).Strict());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Solutions {

    // --- [EXECUTION]

    public static IO<SolutionReport> Solve(Document document, SolutionMode mode = SolutionMode.Regular)
        => (from source in use(static environment => CancellationTokenSource.CreateLinkedTokenSource(environment.Token))
            from token in cancelToken
            from fault in atomIO(Option<Error>.None)
            from watched in HostEvent.Of<SolutionExceptionEventArgs>(handler => document.Solution.SolutionFaulted += handler, handler => document.Solution.SolutionFaulted -= handler)
                .Subscribe(args => ignore(fault.Swap(held => args.Solution.Token == source.Token ? Some(Error.New(args.Exception)) : held)))
            from started in (document.State is DocumentState.Inert
                    ? IO.lift(() => document.Solution.StartWait(source, mode))
                    : IO.liftAsync(() => document.Solution.Start(source, mode)))
                .Map(static solution => Some(solution))
                | @catch(static error => error.Is(Errors.Cancelled), static _ => IO.pure(Option<Solution>.None))
            from report in IO.lift(() => started
                .Filter(solution => solution.Phase is not SolutionPhase.Cancelled || (fault.Value.IsSome && !token.IsCancellationRequested))
                .Match(
                    Some: Fin<SolutionReport> (Solution solution) => (Owned: solution.Token == source.Token, Report: SolutionReport.Of(solution)) switch {
                        (false, var replaced) => Fault.Of(RhinoReason.Taken, replaced.Id),
                        (true, { Phase: SolutionPhase.Completed } completed) => completed,
                        (true, var ended) => ended.Valid.MapFail(error => fault.Value.Map(held => Error.Many(held, error)).IfNone(error)),
                    },
                    None: Fin<SolutionReport> () => token.IsCancellationRequested
                        ? Errors.Cancelled
                        : Fault.Of(SolutionServer.EnableSolutions ? RhinoReason.Taken : RhinoReason.Declined, (document.Identity, mode))))
            select report).Bracket();

    public static IO<(Map<string, ITree> Outputs, SolutionReport Report)> Evaluate(Document document, Map<string, ITree> inputs)
        => (from inner in use(() => GrasshopperIO.IO.Duplicate(document), static held => held.Close())
            from host in use(static () => Document.NewInertDocument(), static held => held.Close())
            from cluster in DocumentEdit.Added(host, new Cluster { InnerDocument = inner, RelayMessages = true })
            from boundary in IO.lift(() => {
                cluster.EnsureMaps(out Listen[] listens, out Shout[] shouts);
                return Seq<(Seq<IDocumentObject?> Members, Func<int, IParameter> Parameter)>((toSeq<IDocumentObject?>(listens), cluster.Parameters.Input), (toSeq<IDocumentObject?>(shouts), cluster.Parameters.Output))
                    .Map(static side => side.Members
                        .Map(static (member, index) => (Member: Optional(member), Index: index))
                        .Choose(slot => slot.Member.Map(found => (Name: found.UserName, Parameter: side.Parameter(slot.Index))))
                        .Strict())
                    .Traverse(static ports => Conversions.Unique(ports, static port => port.Name, StringComparer.Ordinal))
                    .As()
                    .Map(static sides => (Inputs: toHashMap(sides[0]), Outputs: sides[1]));
            })
            from fed in IO.lift(inputs.ToSeq()
                .Traverse(input => boundary.Inputs.Find(input.Key).ToFin(Fault.Of(RhinoReason.Missing, input.Key)).Map(parameter => (Parameter: parameter, Tree: input.Value)))
                .As())
            from assigned in IO.lift(() => fed.Iter(static input => input.Parameter.PersistentDataWeak = input.Tree))
            from report in Solve(host, SolutionMode.Headless)
            select (toMap(boundary.Outputs.Choose(static output => Optional(output.Parameter.State?.Data?.Tree()).Map(tree => (output.Name, tree)))), report))
        .Bracket();

    public static IO<T> Paused<T>(Seq<Document> documents, IO<T> body)
        => (from prior in IO.lift(static () => SolutionServer.EnableSolutions)
            from restarted in Products.Released(when(prior, IO.lift(() => documents.Iter(static document => ignore(document.Solution.Start())))).As())
            from paused in Products.Changed(static () => SolutionServer.EnableSolutions, static enabled => SolutionServer.EnableSolutions = enabled, value: false)
            from stopped in IO.lift(() => documents.Iter(static document => document.Solution.Stop()))
            from value in body
            select value).Bracket();

    // --- [EVENTS]

    public static HostEvent<SolutionReport> Finished(Document document)
        => HostEvent.Of<SolutionEventArgs>(handler => document.Solution.SolutionStopped += handler, handler => document.Solution.SolutionStopped -= handler)
            .Choose(static args => Some(SolutionReport.Of(args.Solution)));
}
