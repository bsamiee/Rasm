using System.ComponentModel;
using Foundation;
using ObjCRuntime;

namespace Rasm.Metal.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("What a native library refused, with its place in the call")]
public sealed record RefusedPlace(object Subject) {
    [Description("Operation of the call, counted from 0")]
    public Option<int> Operation { get; init; }

    [Description("Value of the role in the enumeration of that operation")]
    public Option<int> Role { get; init; }

    [Description("Row of the array the refused control lies in, counted from 0")]
    public Option<int> Row { get; init; }

    public Option<(double Value, double Least, double Most)> Limits { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class SchedulingOutcome {
    extension(scheduling_status status) {
        [Description("Result of a native call. Its error is released here, and the control it refused stands in for the subject")]
        public Fin<Unit> Answered(void* error, object subject) {
            graphics_fault fault = error is null ? default : NativeMethods.graphics_error_read(error);
            using NSError? told = Runtime.GetNSObject<NSError>((nint)error, owns: true);
            Option<Error> cause = Optional(told).Map(static held => Error.New(new NSErrorException(held)));
            object named = Optional(told?.LocalizedFailureReason).Map<object>(static control => control).IfNone(subject);
            object place = fault is { operation: 0u, role: 0u, row: 0u, limited: 0u } ? named : new RefusedPlace(named) {
                Operation = Counted(fault.operation), Role = Counted(fault.role), Row = Counted(fault.row),
                Limits = fault.limited is 0u ? None : Some((fault.value, fault.least, fault.most)),
            };
            return status switch {
                scheduling_status.done => unit,
                scheduling_status.cancelled => Errors.Cancelled,
                scheduling_status.missing => Fault.Of(MetalReason.Missing, place, inner: cause),
                scheduling_status.invalid => Fault.Of(MetalReason.Invalid, place, inner: cause),
                scheduling_status.unsupported => Fault.Of(MetalReason.Unsupported, place, inner: cause),
                scheduling_status.failed => Fault.Of(MetalReason.Failed, place, inner: cause),
                scheduling_status.diverged => Fault.Of(MetalReason.Diverged, place, inner: cause),
                scheduling_status.out_of_memory => Fault.Of(MetalReason.OutOfMemory, place, inner: cause),
                scheduling_status.timed_out => Fault.Of(MetalReason.Stalled, place, inner: cause),
                scheduling_status.interrupted => Fault.Of(MetalReason.Interrupted, place, inner: cause),
            };
        }
    }

    internal static Option<int> Counted(uint place) => place is 0u ? None : Some((int)(place - 1u));
}
