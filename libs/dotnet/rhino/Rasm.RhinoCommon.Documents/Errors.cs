using Rasm.RhinoCommon.Documents.Host;
using Rhino.Commands;

namespace Rasm.RhinoCommon.Documents;

// --- [ERRORS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class RhinoReason : IFaultReason {
    public static readonly RhinoReason Declined = new("host declined");
    public static readonly RhinoReason Missing = new("not found");
    public static readonly RhinoReason Invalid = new("fails validation");
    public static readonly RhinoReason OutOfRange = new("out of range");
    public static readonly RhinoReason Repeated = new("appears more than once");
    public static readonly RhinoReason Mismatched = new("does not match what was expected");
    public static readonly RhinoReason Circular = new("waits on itself");
    public static readonly RhinoReason Unavailable = new("unavailable in the current state");
    public static readonly RhinoReason Unsupported = new("not supported by the host");
    public static readonly RhinoReason Raised = new("script raised");
    public static readonly RhinoReason Unfinished = new("did not complete");
    public static readonly RhinoReason Nothing = new("command ended with nothing");
    public static readonly RhinoReason Exited = new("command ended with Rhino exiting");
    public static readonly RhinoReason Unknown = new("unknown command");
    public static readonly RhinoReason Taken = new("already in use");
    public static readonly RhinoReason Unwritable = new("cannot be written");
    public static readonly RhinoReason Unreadable = new("cannot be read");
    public static readonly RhinoReason Unqualified = new("malformed");
    public static readonly RhinoReason OutOfMemory = new("out of memory");
    public static readonly RhinoReason Failed = new("failed");

    public string Message { get; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RhinoResults {

    private static readonly Seq<(Result Status, Option<RhinoReason> Reason)> s_endings = [
        (Result.ExitRhino, Some(RhinoReason.Exited)),
        (Result.Cancel, None),
        (Result.Nothing, Some(RhinoReason.Nothing)),
        (Result.UnknownCommand, Some(RhinoReason.Unknown)),
    ];

    extension(Result result) {
        public Fin<Unit> ToFin(object subject)
            => Conversions.Known(result).Bind(known => known switch {
                Result.Success => Fin.Succ(unit),
                Result.Cancel or Result.CancelModelessDialog => Errors.Cancelled,
                Result.Failure => Fault.Of(RhinoReason.Declined, subject),
                Result.ExitRhino or Result.Nothing or Result.UnknownCommand =>
                    new Fault<RhinoReason>(subject, s_endings.First(ending => ending.Status == known).Reason),
            });
    }

    extension(Fin<Unit> outcome) {
        public Fin<Result> ToResult() => outcome.Map(static _ => Result.Success).BindFail(Ending);
    }

    extension(IO<Unit> effect) {
        public IO<Result> ToResult() => effect.Map(static _ => Result.Success).Catch(static error => IO.lift(Ending(error))).As();
    }

    extension(Error error) {
        public bool Only(params Seq<RhinoReason> reasons)
            => error.Count > 0 && error.FoldM(leaf => guard<Seq>(leaf is not Fault<RhinoReason> { Reason: var reason } ||
                reason.ForAll(held => reasons.ForAll(wanted => wanted != held)))).As().IsEmpty;

        public bool EndsCommand
            => !error.FoldM(static leaf => guard<Seq>(leaf is Fault<RhinoReason> fault &&
                fault.Reason.IsSome && s_endings.Exists(ending => ending.Reason == fault.Reason))).As().IsEmpty;
    }

    private static Fin<Result> Ending(Error error) {
        HashSet<RhinoReason> reasons = toHashSet(error.FoldM(static leaf => leaf is Fault<RhinoReason> { Reason: var reason } ? reason.ToSeq() : []).As());
        return s_endings.Find(ending => ending.Reason.Match(Some: reasons.Contains, None: () => error.Is(Errors.Cancelled)))
            .Map(static ending => ending.Status).ToFin(error);
    }
}
