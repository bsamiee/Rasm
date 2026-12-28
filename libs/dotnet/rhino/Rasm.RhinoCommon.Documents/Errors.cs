using Rasm.RhinoCommon.Documents.Host;
using Rhino.Commands;

namespace Rasm.RhinoCommon.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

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
    public static readonly RhinoReason Busy = new("busy");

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

    private static readonly FrozenSet<RhinoReason> s_endingReasons = s_endings.Choose(static ending => ending.Reason).ToFrozenSet();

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
        public bool Only(params Seq<RhinoReason> reasons) => error.Count > 0 && AllMatch(error, reasons);

        public bool EndsCommand => HasEnding(error);

        public Error Indexed(int index) => Error.Many(error.FoldM(leaf => Seq(leaf is Fault<RhinoReason> { Index.IsNone: true } fault ? fault.At(index) : leaf)).As());
    }

    private static bool AllMatch(Error error, Seq<RhinoReason> reasons) => error switch {
        ManyErrors many => !many.Errors.IsEmpty && many.Errors.ForAll(child => AllMatch(child, reasons)),
        Fault<RhinoReason> { Reason: var reason } => reason.Exists(held => reasons.Exists(wanted => wanted == held)),
        _ => false,
    };

    private static bool HasEnding(Error error) => error switch {
        ManyErrors many => many.Errors.Exists(HasEnding),
        Fault<RhinoReason> { Reason: var reason } => reason.Exists(s_endingReasons.Contains),
        _ => false,
    };

    private static bool ContainsReason(Error error, RhinoReason wanted) => error switch {
        ManyErrors many => many.Errors.Exists(child => ContainsReason(child, wanted)),
        Fault<RhinoReason> { Reason: var reason } => reason.Exists(held => held == wanted),
        _ => false,
    };

    private static Fin<Result> Ending(Error error)
        => s_endings.Find(ending => ending.Reason.Match(Some: wanted => ContainsReason(error, wanted), None: () => error.Is(Errors.Cancelled)))
            .Map(static ending => ending.Status).ToFin(error);
}
