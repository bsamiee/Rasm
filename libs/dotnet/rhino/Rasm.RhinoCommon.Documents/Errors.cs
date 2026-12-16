using System.Collections.Generic;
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

    private static readonly Seq<Result> s_precedence = [Result.ExitRhino, Result.Cancel, Result.Nothing, Result.UnknownCommand];

    private static readonly FrozenDictionary<RhinoReason, Result> s_endings =
        s_precedence.Choose(static result => result.ToFin(result) is Fin<Unit>.Fail(Fault<RhinoReason> fault) ? fault.Reason.Map(reason => KeyValuePair.Create(reason, result)) : None)
            .ToFrozenDictionary();

    extension(Result result) {
        public Fin<Unit> ToFin(object subject)
            => Conversions.Known(result).Bind(known => known switch {
                Result.Success => Fin.Succ(unit),
                Result.Cancel or Result.CancelModelessDialog => Errors.Cancelled,
                Result.Nothing => Fault.Of(RhinoReason.Nothing, subject),
                Result.ExitRhino => Fault.Of(RhinoReason.Exited, subject),
                Result.UnknownCommand => Fault.Of(RhinoReason.Unknown, subject),
                Result.Failure => Fault.Of(RhinoReason.Declined, subject),
            });
    }

    extension(Fin<Unit> outcome) {
        public Fin<Result> ToResult()
            => outcome.Map(static _ => Result.Success).BindFail(static error => s_precedence.Find(toHashSet(error.AsIterable().Choose(Ending)).Contains).ToFin(error));
    }

    extension(IO<Unit> effect) {
        public IO<Result> ToResult() => effect.Map(static _ => Result.Success).Catch(static error => IO.lift(Fin.Fail<Unit>(error).ToResult())).As();
    }

    extension(Error error) {
        public bool EndsCommand => error.AsIterable().Exists(static leaf => Reason(leaf).IsSome);
    }

    private static Option<Result> Ending(Error leaf) => Reason(leaf) || Conversions.Present(leaf.Is(Errors.Cancelled), Result.Cancel);

    private static Option<Result> Reason(Error leaf)
        => leaf.Filter<Fault<RhinoReason>>().Head is Fault<RhinoReason> fault ? fault.Reason.Bind(static reason => s_endings.TryGetValue(reason, out Result result) ? Some(result) : None) : None;
}
