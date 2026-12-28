using System.ComponentModel;

namespace Rasm.Metal.Frames;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("What commands read and a Metal 4 queue does not keep alive for them. Dispose of it when they end, which GpuCommands.Keep does")]
public sealed class FrameResources : IDisposable {
    private readonly Seq<IDisposable> _held;

    internal FrameResources(params Seq<IDisposable> held) => _held = held;

    public void Dispose() => _held.Iter(static owner => owner.Dispose());
}
