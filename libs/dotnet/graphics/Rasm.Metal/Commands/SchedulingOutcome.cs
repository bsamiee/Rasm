using System.ComponentModel;
using Foundation;
using ObjCRuntime;

namespace Rasm.Metal.Commands;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class SchedulingOutcome {
    extension(scheduling_status status) {
        [Description("Result of a native call. Its error is released here, and the control it refused stands in for the subject")]
        public Fin<Unit> Answered(void* error, object subject) {
            using NSError? told = Runtime.GetNSObject<NSError>((nint)error, owns: true);
            Option<Error> cause = Optional(told).Map(static held => Error.New(new NSErrorException(held)));
            object place = Optional(told?.LocalizedFailureReason).Map<object>(static control => control).IfNone(subject);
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
            };
        }
    }
}
