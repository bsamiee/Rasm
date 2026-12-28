using System.Buffers.Binary;
using System.Reflection;
using System.Runtime.CompilerServices;
using CommunityToolkit.HighPerformance.Buffers;
using Foundation;
using Metal;
using Rasm.Metal.Commands;
using Rasm.Traversals;

namespace Rasm.Metal.Pipelines;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ArgumentSlots(Action<nint, nuint, nuint> Bytes, Action<IMTLBuffer, nuint, nuint> Buffer) {
    internal static ArgumentSlots Of(IMTLComputeCommandEncoder pass) => new(pass.SetBytes, pass.SetBuffer);

    internal static ArgumentSlots Of(IMTLRenderCommandEncoder pass) => new(
        (bytes, length, slot) => { pass.SetVertexBytes(bytes, length, slot); pass.SetFragmentBytes(bytes, length, slot); },
        (buffer, offset, slot) => { pass.SetVertexBuffer(buffer, offset, slot); pass.SetFragmentBuffer(buffer, offset, slot); });

    internal void Inline<T>(ReadOnlySpan<T> values, nuint slot) where T : unmanaged {
        fixed (T* start = values)
            Bytes((nint)start, (nuint)values.Length * (nuint)Unsafe.SizeOf<T>(), slot);
    }
}

internal readonly record struct ThreadgroupShape(MTLSize Size, bool Exact = true) {
    internal static ThreadgroupShape AtMost(nint width) => new(new MTLSize(width, 1, 1), Exact: false);
}

internal sealed record KernelDispatch(Assembly Library, string Function, Parameters Parameters) {
    internal Seq<string> Steps { get; init; }
    internal Seq<(int Index, uint Value)> Constants { get; init; }
    internal string Name => Steps.IsEmpty ? Function : string.Join(' ', Steps);
    internal ReadOnlyMemory<byte> Companion { get; init; }
    internal long WorkUnits { get; init => field = long.Max(1, value); } = 1L;
    internal bool SupportsRegions { get; init; } = Library == typeof(KernelDispatch).Assembly;
    internal Option<ThreadgroupShape> Collective { get; init; }
    internal Option<nuint> ThreadgroupMemory { get; init; }
    internal (int Width, int Height) Block { get; init; } = (1, 1);
    internal bool Vertical { get; init; }
    internal bool WritesLayers { get; init; }
    internal int DestinationSlot { get; init; }
    internal string Vertex { get; init; } = "present_vertex";

    internal IO<Unit> Encode(
        CommandStream stream, IMTLTexture destination, Seq<Option<IMTLTexture>> textures,
        Seq<(int Offset, IMTLTexture Texture)> handles = default,
        Option<IMTLBuffer> inputBuffer = default, ReadOnlyMemory<float> inlineWeights = default,
        Option<MTLRegion> coverage = default)
        => (from owner in use(stream.Pipelines.Kernel(this))
            let pipeline = owner.Value.State
            from pieces in IO.lift(Pieces(stream, owner.Value, coverage.IfNone(new MTLRegion(default, destination.DispatchSize))))
            from arguments in Arguments(pipeline.Device, handles)
            from companion in Companion.IsEmpty ? IO.pure<Action<ArgumentSlots>>(static _ => { }) : Argument(pipeline.Device, () => Companion.Span, 1)
            from weights in inlineWeights.IsEmpty ? IO.pure<Action<ArgumentSlots>>(slots => inputBuffer.Iter(input => slots.Buffer(input, 0, 2)))
                : Argument(pipeline.Device, () => inlineWeights.Span, 2)
            let images = (textures.Take(DestinationSlot).Add(Some(destination)) + textures.Skip(DestinationSlot)).Strict()
            let slots = images.Map(static (texture, index) => texture.Map(image => (Index: (nuint)index, Texture: image))).Choose(identity).Strict()
            let unbound = owner.Value.Bindings.Keys.Any(binding => binding switch {
                (MTLBindingType.Texture, var index) => images.At((int)index).Flatten().IsNone,
                (MTLBindingType.Buffer, 1) => Companion.IsEmpty,
                (MTLBindingType.Buffer, 2) => inputBuffer.IsNone && inlineWeights.IsEmpty,
                _ => false,
            })
            let tables = handles.Map(static handle => handle.Texture).Distinct().Strict()
            let touched = (slots.Map(slot => ((IMTLResource)slot.Texture, owner.Value.Writes(MTLBindingType.Texture, slot.Index)))
                + inputBuffer.ToSeq().Map(buffer => ((IMTLResource)buffer, owner.Value.Writes(MTLBindingType.Buffer, 2)))
                + tables.Map(static table => ((IMTLResource)table, false))).ToArray()
            from issued in IO.lift(() => Issued(unbound ? stream.Settled() : stream, pipeline, pieces, slots, tables, touched, arguments + companion + weights))
            select issued).Bracket();

    internal static IO<Unit> Draw(
        CommandStream stream, IMTLTexture destination,
        Seq<(KernelDispatch Step, IMTLTexture Source, Seq<(int Offset, IMTLTexture Texture)> Handles)> draws, Option<MTLRegion> coverage = default) {
        MTLRegion covered = coverage.IfNone(new MTLRegion(default, destination.DispatchSize));
        string name = draws[0].Step.Name;
        long taps = draws.Sum(static draw => draw.Step.WorkUnits);
        return (from pipeline in use(stream.Pipelines.Drawing(draws[0].Step, destination.PixelFormat))
                from pieces in IO.lift(stream.Regions(name, (nuint)covered.Size.Width, (nuint)covered.Size.Height, taps, new MTLSize(1, 1, 1)))
                from bound in draws.MapM(draw => draw.Step.Arguments(destination.Device, draw.Handles).Map(arguments => (draw.Source, draw.Handles, Arguments: arguments)))
                from drawn in pieces.IterM(piece => Drawn(piece, pipeline.Value, bound))
                select drawn).Bracket();

        IO<Unit> Drawn(
            MTLRegion piece, IMTLRenderPipelineState pipeline, Seq<(IMTLTexture Source, Seq<(int Offset, IMTLTexture Texture)> Handles, Action<ArgumentSlots> Arguments)> bound) {
            MTLLoadAction load = (piece.Size.Width, piece.Size.Height) == ((nint)destination.Width, (nint)destination.Height) ? MTLLoadAction.DontCare : MTLLoadAction.Load;
            long work = long.CreateSaturating((Int128)piece.Size.Width * piece.Size.Height * taps);
            return CommandStream.Encoded(() => stream.Drawing(name, destination, load, work), pass => {
                ArgumentSlots slots = ArgumentSlots.Of(pass);
                pass.InsertDebugSignpost(name);
                pass.SetRenderPipelineState(pipeline);
                slots.Inline([(uint)destination.Width, (uint)destination.Height], 1);
                pass.SetScissorRect(new MTLScissorRect((nuint)(covered.Origin.X + piece.Origin.X), (nuint)(covered.Origin.Y + piece.Origin.Y),
                    (nuint)piece.Size.Width, (nuint)piece.Size.Height));
                bound.Iter(draw => {
                    draw.Arguments(slots);
                    pass.SetFragmentTexture(draw.Source, 1);
                    draw.Handles.Map(static handle => handle.Texture).Distinct().Iter(texture => pass.UseResource(texture, MTLResourceUsage.Read, MTLRenderStages.Vertex | MTLRenderStages.Fragment));
                    pass.DrawPrimitives(MTLPrimitiveType.TriangleStrip, 0, 4);
                });
            }, name);
        }
    }

    internal Fin<Seq<(metal_grid_origin Origin, MTLSize Grid, MTLSize Group, long WorkUnits)>> Pieces(CommandStream stream, ComputeProgram program, MTLRegion coverage) {
        if (coverage.Size is not { Width: > 0, Height: > 0, Depth: > 0 })
            return Seq<(metal_grid_origin, MTLSize, MTLSize, long)>();

        nuint width = (nuint)((coverage.Size.Width - 1) / Block.Width + 1);
        nuint height = (nuint)((coverage.Size.Height - 1) / Block.Height + 1);
        nint depth = WritesLayers ? 1 : coverage.Size.Depth;
        long work = long.CreateSaturating((Int128)depth * WorkUnits);
        MTLSize threads = Group(program.State, Some(Collective.Map(static shape => shape.Size).IfNone(() => {
            nint budget = (nint)long.Max(1L, CommandStream.GroupBudget / work);
            nint lanes = nint.Min((nint)program.State.ThreadExecutionWidth, budget);
            return new MTLSize(lanes, budget / lanes, 1);
        })), Vertical);
        MTLSize step = Collective.IsSome ? new MTLSize(1, 1, 1) : threads;
        MTLSize scale = Collective.IsSome ? threads : new MTLSize(1, 1, 1);
        bool split = SupportsRegions && program.ReadsOrigin;
        return from supported in Fault.Unless(!Collective.Exists(shape => shape.Exact && (shape.Size.Width, shape.Size.Height, shape.Size.Depth) != (threads.Width, threads.Height, threads.Depth)),
                    MetalReason.Unsupported, (Name, Collective))
               from origin in Fault.Unless(coverage.Origin.Z is 0 && (program.ReadsOrigin || (coverage.Origin.X, coverage.Origin.Y) == (0, 0)),
                       MetalReason.Unsupported, (Name, coverage.Origin))
               from regions in split ? stream.Regions(Name, width, height, work, step) : CommandStream.Whole(width, height, work)
               select regions.Map(region => (
                   Origin: new metal_grid_origin {
                       x = (uint)(coverage.Origin.X + region.Origin.X * scale.Width), y = (uint)(coverage.Origin.Y + region.Origin.Y * scale.Height),
                   },
                   Grid: new MTLSize(region.Size.Width, region.Size.Height, depth),
                   Group: threads,
                   WorkUnits: long.CreateSaturating((Int128)region.Size.Width * region.Size.Height * work)));
    }

    internal static MTLSize Group(IMTLComputePipelineState pipeline, Option<MTLSize> limit = default, bool vertical = false) {
        MTLSize device = Oriented(pipeline.Device.MaxThreadsPerThreadgroup);
        MTLSize bound = limit.IfNone(new MTLSize((nint)pipeline.ThreadExecutionWidth, nint.MaxValue, 1));
        nint most = (nint)pipeline.MaxTotalThreadsPerThreadgroup;
        nint width = nint.Min(nint.Min(bound.Width, device.Width), most);
        nint height = nint.Min(nint.Min(bound.Height, device.Height), most / width);
        return Oriented(new MTLSize(width, height, nint.Min(nint.Min(bound.Depth, device.Depth), most / (width * height))));

        MTLSize Oriented(MTLSize size) => vertical ? new MTLSize(size.Height, size.Width, size.Depth) : size;
    }

    private IO<Action<ArgumentSlots>> Arguments(IMTLDevice device, Seq<(int Offset, IMTLTexture Texture)> handles) {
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

    private static IO<Action<ArgumentSlots>> Argument<T>(IMTLDevice device, Func<ReadOnlySpan<T>> values, nuint slot) where T : unmanaged
        => (long)values().Length * Unsafe.SizeOf<T>() < 4096
            ? IO.pure<Action<ArgumentSlots>>(slots => slots.Inline(values(), slot))
            : use(IO.lift(() => Shared(device, values()))).Map<Action<ArgumentSlots>>(buffer => slots => slots.Buffer(buffer, 0, slot));

    private static Fin<IMTLBuffer> Shared<T>(IMTLDevice device, ReadOnlySpan<T> values) where T : unmanaged {
        nuint length = (nuint)values.Length * (nuint)Unsafe.SizeOf<T>();
        fixed (T* start = values)
            return Optional(device.CreateBuffer((nint)start, length, MTLResourceOptions.StorageModeShared)).ToFin(Fault.Of(MetalReason.Refused, length));
    }

    private Fin<Unit> Issued(
        CommandStream stream, IMTLComputePipelineState pipeline, Seq<(metal_grid_origin Origin, MTLSize Grid, MTLSize Group, long WorkUnits)> pieces,
        Seq<(nuint Index, IMTLTexture Texture)> slots, Seq<IMTLTexture> handles, (IMTLResource Resource, bool Written)[] touched,
        Action<ArgumentSlots> bindBuffers) {
        using NSAutoreleasePool pool = new();
        return pieces.FoldM(unit, (_, piece) => stream.Dispatching(Name, piece.WorkUnits, touched).Map(pass => {
            pass.InsertDebugSignpost(Name);
            pass.SetComputePipelineState(pipeline);
            ArgumentSlots arguments = ArgumentSlots.Of(pass);
            bindBuffers(arguments);
            arguments.Inline([piece.Origin.x, piece.Origin.y, 0u], ShadingTypes.grid_origin_slot);
            ThreadgroupMemory.IfSome(length => pass.SetThreadgroupMemoryLength(length, 0));
            slots.Iter(slot => pass.SetTexture(slot.Texture, slot.Index));
            handles.Iter(resource => pass.UseResource(resource, MTLResourceUsage.Read));
            (Collective.IsSome ? pass.DispatchThreadgroups : (Action<MTLSize, MTLSize>)pass.DispatchThreads)(piece.Grid, piece.Group);
            return unit;
        })).As();
    }
}
