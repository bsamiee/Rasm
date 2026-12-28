using System.ComponentModel;
using Metal;

namespace Rasm.Metal.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A shared event reaching a value, for work that ends on another queue, device or process")]
public readonly record struct EventSignal(IMTLSharedEvent Event, ulong Value);

[Description("GPU work that can end: a Metal 3 command buffer, one commit of a Metal 4 queue, or a signal")]
public readonly union GpuCommands(IMTLCommandBuffer, MTL4CommitOptions, EventSignal) {
    [Description("Disposes of the owner once these commands end, whether they succeed or fail. Call it before a command buffer or commit is submitted")]
    public Unit Keep(IDisposable owner)
        => this switch {
            CommandStream stream => stream.Resources.Keep(owner),
            IMTLCommandBuffer command => fun(() => command.AddCompletedHandler(_ => owner.Dispose()))(),
            MTL4CommitOptions commit => fun(() => commit.AddFeedbackHandler(_ => owner.Dispose()))(),
            EventSignal signal => fun(() => signal.Event.NotifyListener(MTLSharedEventListener.SharedListener, signal.Value, (_, _) => owner.Dispose()))(),
        };
}
