using System.Buffers.Binary;
using System.Reflection;
using System.Runtime.CompilerServices;
using BitFaster.Caching;
using CommunityToolkit.HighPerformance.Buffers;
using Foundation;
using Metal;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;

namespace Rasm.Metal.Pipelines;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record KernelDispatch(Assembly Library, string Function, Parameters Parameters) {
    internal long WorkUnits { get; init => field = long.Max(1, value); } = 1L;
    internal bool SupportsRegions { get; init; } = true;
    internal Option<MTLSize> GroupLimit { get; init; }
    internal Option<nuint> ThreadgroupMemory { get; init; }
    internal (int Width, int Height) Block { get; init; } = (1, 1);
    internal bool Vertical { get; init; }

    internal IO<Unit> Encode(
        CommandStream stream, IO<Lifetime<IMTLComputePipelineState>> acquire, IMTLTexture destination, Seq<Option<IMTLTexture>> textures,
        Seq<(int Offset, IMTLTexture Texture)> handles = default,
        Option<PixelExtent> codedExtent = default, Option<IMTLBuffer> inputBuffer = default, ReadOnlyMemory<float> inlineWeights = default)
        => (from owner in use(acquire)
            let pipeline = owner.Value
            from pieces in IO.lift(Pieces(pipeline, destination, codedExtent))
            from arguments in Arguments(pipeline.Device, handles)
            from weights in inlineWeights.IsEmpty ? IO.pure<Action<IMTLComputeCommandEncoder>>(pass => inputBuffer.Iter(input => pass.SetBuffer(input, 0, 2)))
                : Argument(pipeline.Device, () => inlineWeights.Span, 2)
            let slots = Some(destination).Cons(textures).Map(static (texture, index) => texture.Map(image => (Index: (nuint)index, Texture: image)))
                .Choose(identity).Strict()
            from issued in IO.lift(() => Issued(slots.Count == textures.Count + 1 ? stream : stream.Settled(), pipeline, pieces, slots,
                handles.Map(static handle => handle.Texture).Distinct().Strict(), arguments + weights))
            select issued).Bracket();

    private Fin<Seq<(metal_grid_origin Origin, MTLSize Grid, MTLSize Group, long WorkUnits)>> Pieces(
        IMTLComputePipelineState pipeline, IMTLTexture destination, Option<PixelExtent> codedExtent) {
        nuint width = (destination.Width - 1) / (nuint)Block.Width + 1;
        nuint height = (destination.Height - 1) / (nuint)Block.Height + 1;
        MTLSize group = Group(pipeline, GroupLimit);
        MTLSize threads = Vertical ? new MTLSize(group.Height, group.Width, 1) : group;
        return GroupLimit.IsSome
            ? Seq((default(metal_grid_origin), new MTLSize((nint)width, (nint)height, 1), threads, long.CreateSaturating((Int128)width * (Int128)height * WorkUnits)))
            : from covered in codedExtent.Match(
                  Some: coded => TexturePool.Bounded(coded).Map(extent => (
                      Work: CodecWork(extent, width, height, WorkUnits, threads), Width: PaddedLength(width, threads.Width), Height: PaddedLength(height, threads.Height))),
                  None: () => (Work: WorkUnits, Width: width, Height: height))
              let alignment = SupportsRegions ? threads : new MTLSize((nint)covered.Width, (nint)covered.Height, 1)
              from regions in CommandStream.Regions(covered.Width, covered.Height, covered.Work, alignment)
              select regions.Map(region => (
                  Origin: new metal_grid_origin { x = (uint)region.Origin.X, y = (uint)region.Origin.Y },
                  Grid: new MTLSize(nint.Min(region.Size.Width, (nint)width - region.Origin.X), nint.Min(region.Size.Height, (nint)height - region.Origin.Y), 1),
                  Group: threads,
                  WorkUnits: region.Size.Width * region.Size.Height * covered.Work));
    }

    internal static MTLSize Group(IMTLComputePipelineState pipeline, Option<MTLSize> limit = default) {
        MTLSize bound = limit.IfNone(new MTLSize((nint)pipeline.ThreadExecutionWidth, nint.MaxValue, 1));
        nint most = (nint)pipeline.MaxTotalThreadsPerThreadgroup;
        nint width = nint.Min(bound.Width, most);
        return new MTLSize(width, nint.Min(bound.Height, most / width), 1);
    }

    private static nuint PaddedLength(nuint extent, nint lanes) => lanes > 0 && extent > (nuint)lanes ? (extent + (nuint)lanes - 1) / (nuint)lanes * (nuint)lanes : extent;

    private static long CodecWork(PixelExtent coded, nuint width, nuint height, long work, MTLSize group) {
        (long columns, long rows) = (long.Min((long)width, group.Width), long.Min((long)height, group.Height));
        (long paddedColumns, long boxColumns, long tentColumns) = CodecSpan((long)width, coded.Width, columns, 32);
        (long paddedRows, long boxRows, long tentRows) = CodecSpan((long)height, coded.Height, rows, 16);
        Int128 threads = (Int128)columns * rows;
        Int128 groupWork = (Int128)paddedColumns * paddedRows * work + Math.BigMul(boxColumns, boxRows);
        return long.CreateSaturating((groupWork + threads - 1) / threads + Math.BigMul(tentColumns, tentRows));
    }

    private static (long Padded, long Box, long Tent) CodecSpan(long frame, long coded, long lanes, long mcu) {
        long reach = (coded + frame - 1) / frame;
        long tentTaps = 2 * reach + 1;
        long codedIntervals = ((lanes - 1) * coded + frame - 1) / frame;
        long taps = long.Min(coded, codedIntervals + tentTaps);
        long padded = Blocks(mcu) * mcu;
        long boxTaps = long.Max(1, frame / coded) + 1;
        return (padded, padded * boxTaps, Blocks(8) * tentTaps);

        long Blocks(long block) => long.Min((coded + block - 1) / block, (taps + 2 * block - 2) / block);
    }

    private IO<Action<IMTLComputeCommandEncoder>> Arguments(IMTLDevice device, Seq<(int Offset, IMTLTexture Texture)> handles) {
        int size = Parameters.Bytes.Length;
        int length = int.Max(Parameters.HeaderSize, Parameters.AlignedLength);
        return handles.IsEmpty && size == length
            ? Argument(device, () => Parameters.Bytes.Span, 0)
            : use(() => MemoryOwner<byte>.Allocate(length, AllocationMode.Clear))
                .Bind(bytes => {
                    Parameters.Bytes.Span.CopyTo(bytes.Span);
                    handles.Iter(handle => BinaryPrimitives.WriteUInt64LittleEndian(bytes.Span[handle.Offset..], handle.Texture.GpuResourceId.Impl));
                    return Argument(device, () => bytes.Span, 0);
                });
    }

    private static IO<Action<IMTLComputeCommandEncoder>> Argument<T>(IMTLDevice device, Func<ReadOnlySpan<T>> values, nuint slot) where T : unmanaged
        => (long)values().Length * Unsafe.SizeOf<T>() < 4096
            ? IO.pure<Action<IMTLComputeCommandEncoder>>(pass => Inlined(pass, values(), slot))
            : use(IO.lift(() => Shared(device, values()))).Map<Action<IMTLComputeCommandEncoder>>(buffer => pass => pass.SetBuffer(buffer, 0, slot));

    private static unsafe Fin<IMTLBuffer> Shared<T>(IMTLDevice device, ReadOnlySpan<T> values) where T : unmanaged {
        nuint length = (nuint)values.Length * (nuint)Unsafe.SizeOf<T>();
        fixed (T* start = values)
            return Optional(device.CreateBuffer((nint)start, length, MTLResourceOptions.StorageModeShared)).ToFin(Fault.Of(MetalReason.Refused, length));
    }

    internal static unsafe void Inlined<T>(IMTLComputeCommandEncoder pass, ReadOnlySpan<T> values, nuint slot) where T : unmanaged {
        fixed (T* start = values)
            pass.SetBytes((nint)start, (nuint)values.Length * (nuint)Unsafe.SizeOf<T>(), slot);
    }

    private Fin<Unit> Issued(
        CommandStream stream, IMTLComputePipelineState pipeline, Seq<(metal_grid_origin Origin, MTLSize Grid, MTLSize Group, long WorkUnits)> pieces,
        Seq<(nuint Index, IMTLTexture Texture)> slots, Seq<IMTLTexture> handles, Action<IMTLComputeCommandEncoder> bindBuffers) {
        using NSAutoreleasePool pool = new();
        return pieces.FoldM(unit, (_, piece) => stream.Dispatching(Function, piece.WorkUnits).Map(pass => {
            pass.InsertDebugSignpost(Function);
            pass.SetComputePipelineState(pipeline);
            bindBuffers(pass);
            ThreadgroupMemory.IfSome(length => pass.SetThreadgroupMemoryLength(length, 0));
            slots.Iter(slot => pass.SetTexture(slot.Texture, slot.Index));
            handles.Iter(resource => pass.UseResource(resource, MTLResourceUsage.Read));
            return GroupLimit.IsSome
                ? DispatchGroups(pass, piece.Grid, piece.Group)
                : DispatchThreads(pass, piece.Origin, piece.Grid, piece.Group);
        })).As();
    }

    private static Unit DispatchGroups(IMTLComputeCommandEncoder pass, MTLSize grid, MTLSize group) {
        pass.DispatchThreadgroups(grid, group);
        return unit;
    }

    private static Unit DispatchThreads(IMTLComputeCommandEncoder pass, metal_grid_origin origin, MTLSize grid, MTLSize group) {
        Inlined(pass, new ReadOnlySpan<metal_grid_origin>(in origin), 1);
        pass.DispatchThreads(grid, group);
        return unit;
    }
}
