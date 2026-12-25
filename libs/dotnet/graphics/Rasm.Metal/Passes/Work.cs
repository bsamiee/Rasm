using System.IO.Hashing;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum TargetKind { Written, Drawn }

internal closed record Work {
    internal TargetKind Target => this is FusedChain or Layers ? TargetKind.Drawn : TargetKind.Written;

    public sealed record Supplied(Option<GuideRole> Role = default) : Work;
    public sealed record Data(ImageSource Source) : Work;
    public sealed record Cached(IMTLTexture Texture) : Work;
    public sealed record FusedChain(PixelPass Source, Seq<KernelDispatch> Steps) : Work;
    public sealed record Layers(PixelPass Backdrop, Seq<(KernelDispatch Blend, PixelPass Layer)> Drawn) : Work;
    public sealed record Kernel(KernelDispatch Dispatch, Seq<PixelPass> Textures = default, Seq<PixelTable> Tables = default, Option<PixelExtent> Extent = default) : Work {
        internal Option<(PixelExtent Extent, Option<(Seq<KernelDispatch> Into, Seq<KernelDispatch> Back)> Resampling)> Coded { get; init; }
    }

    public sealed record Render(
        Func<StructuralHash, Fin<(XxHash128 Digest, Seq<UInt128> Edges)>> Digest,
        Func<CommandScope, Node, IO<MPSImage>> Encode,
        bool Stable = true, bool CacheOutput = true, bool Retain = false) : Work;

    internal static Work Draw<T>(
        T state, TensorImage output, Func<CommandScope, T, MPSImage, IO<Unit>> encode)
        => new Render(hash => hash.Appended((new XxHash128(), []), (state, output)),
            (scope, node) => scope.Produced(node, output, destination => encode(scope, state, destination)));

    internal static Work Transform<T>(
        PixelPass input, T state, Func<CommandScope, T, MPSImage, MPSImage, IO<Unit>> encode,
        Func<T, PixelExtent, Fin<PixelExtent>>? size = null, bool stable = true, bool cacheOutput = true, bool retain = false)
        => new Render(hash => hash.Appended((new XxHash128(), []), (input, state)),
            (scope, node) => scope.Transform(node, input, extent => size is null ? extent : size(state, extent),
                (source, destination) => encode(scope, state, source, destination)),
            stable, cacheOutput, retain);
}
