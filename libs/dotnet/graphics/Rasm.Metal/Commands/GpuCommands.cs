using System.ComponentModel;
using Metal;

namespace Rasm.Metal.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("GPU work that can end: a Metal 3 command buffer, one commit of a Metal 4 queue, or work of another queue, device or process that ends with a shared event reaching a value")]
public readonly union GpuCommands(IMTLCommandBuffer, MTL4CommitOptions, (IMTLSharedEvent Event, ulong Value)) {
    [Description("Disposes of the owner once these commands end, whether they succeed or fail. Call it before a command buffer or commit is submitted")]
    public Unit Keep(IDisposable owner)
        => this switch {
            CommandStream stream => stream.Resources.Keep(owner),
            IMTLCommandBuffer command => fun(() => command.AddCompletedHandler(_ => owner.Dispose()))(),
            MTL4CommitOptions commit => fun(() => commit.AddFeedbackHandler(_ => owner.Dispose()))(),
            ValueTuple<IMTLSharedEvent, ulong>(var signaled, var value) => fun(() => signaled.NotifyListener(MTLSharedEventListener.SharedListener, value, (_, _) => owner.Dispose()))(),
        };
}
