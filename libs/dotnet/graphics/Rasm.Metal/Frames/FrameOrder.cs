using System.ComponentModel;
using Metal;
using Rasm.Imaging;
using Rasm.Metal.Commands;
using Rasm.Metal.Reconstruction;

namespace Rasm.Metal.Frames;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Place of a frame among other work on the GPU: what it waits for, what waits for it, and the frames it goes on from")]
public record FrameOrder {
    [Description("A frame goes ahead of other work. State another pace for a render nobody is watching, such as one that goes to a file")]
    public WorkPace Pace { get; init; } = WorkPace.Frame;

    [Description("Metal 4 queue this frame is a part of. It starts once all that was committed there before has ended, and what is committed there after it is submitted waits for it")]
    public Option<IMTL4CommandQueue> Queue { get; init; }

    [Description("Values other queues or devices reach before the GPU starts this frame. The frames submitted after it on the same GPU wait with it")]
    public Seq<(IMTLSharedEvent Event, ulong Value)> Waits { get; init; }

    [Description("Values the frame reaches when it ends, also where it fails or is refused, so nobody waits for it in vain")]
    public Seq<(IMTLSharedEvent Event, ulong Value)> Signals { get; init; }

    [Description("Frames before this one, for steps that gather light or motion over time. Without it those steps start afresh, as they do after a frame that failed or was dropped")]
    public Option<TemporalHistory> History { get; init; }

    [Description("Whether the frames before show something else, as at a cut")]
    public bool Reset { get; init; }

    [Description("Turn this frame takes on the queue it is a part of, which reaches 1 once the queue comes to it and 2 once the frame has ended")]
    private Option<(IMTL4CommandQueue Queue, IMTLSharedEvent Event)> Turn { get; init; }

    internal Option<FrameTextures> Textures => Optional(this as FrameTextures);

    [Description("The same alone, for a rehearsal nobody waits for")]
    internal FrameOrder Apart => this with { Queue = None, Waits = [], Signals = [], History = None };

    internal Fin<FrameOrder> Ordered(IMTLDevice device)
        => Queue.Traverse(queue => Optional(device.CreateSharedEvent()).ToFin(Fault.Of(MetalReason.Refused, nameof(Queue))).Map(turn => {
            queue.SignalEvent(turn, 1);
            return this with { Turn = Some((queue, turn)), Waits = Waits.Add((turn, 1)), Signals = Signals.Add((turn, 2)) };
        })).As().Map(ordered => ordered.IfNone(this));

    internal Unit Followed() => Turn.Iter(static turn => turn.Queue.WaitForEvent(turn.Event, 2));

    internal Unit Raised() => Signals.Filter(static signal => signal.Event.SignaledValue < signal.Value).Iter(static signal => signal.Event.SignaledValue = signal.Value);

    internal virtual Fin<Unit> Kept(CommandResources resources) => Turn.Iter(turn => resources.Keep(turn.Event));
}
