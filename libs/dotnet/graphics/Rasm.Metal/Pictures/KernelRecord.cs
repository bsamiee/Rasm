using System.Buffers.Binary;
using System.IO.Hashing;
using System.Numerics;
using System.Reflection;
using Foundation;
using Metal;
using Rasm.Imaging.Shading;
using Rasm.Imaging;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;
using Rasm.Storage.Digests;
using Rasm.Traversals;

namespace Rasm.Metal.Pictures;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ARGUMENTS]

internal readonly record struct BufferRange(IMTLBuffer Buffer, nuint Offset = 0);

internal readonly union KernelBuffer(BoundRecord, BufferRange) {
    internal bool IsEmpty => this is BoundRecord { Bytes.IsEmpty: true };
}

internal readonly union KernelArgument(Option<IMTLTexture>, KernelBuffer);

// --- [KERNELS]

internal sealed record KernelRecord(Assembly Library, string Function, BoundRecord Record) {
    private const int InlineBytes = 4096;

    internal static Assembly Shaders { get; } = typeof(KernelRecord).Assembly;

    internal Seq<(int Index, uint Value)> Constants { get; init; } = [];
    internal Option<KernelGrid> Grid { get; init; }
    internal int GroupBytes { get; init; }
    internal Option<BoundRecord> Parameters => Record.Bytes.IsEmpty ? None : Some(Record);

    // --- [RECORDS]

    internal static KernelRecord Of(PixelKernel kernel) => new(kernel.Library == typeof(PixelKernel).Assembly ? Shaders : kernel.Library, kernel.Entry, kernel.Record) { Constants = kernel.Constants };

    internal static Fin<DistanceProgram> Plain(DistanceField field, Matrix3x2 frame)
        => DistanceProgram.Of(field, frame).Bind(static shape => Fault.Unless(shape.Distances.IsNone, ImagingReason.Unsupported, nameof(DistanceField.Traced)).Map(_ => shape));

    internal static Seq<BoundRecord> Walked(DistanceProgram shape) => shape.Steps.Map(static step => BoundRecord.Of(step)).Strict();

    // --- [ENCODING]

    internal IO<Unit> Encode(CommandScope scope, Seq<KernelArgument> written, Seq<KernelArgument> read) {
        Seq<KernelBuffer> rows = Parameters.Map(static record => new KernelBuffer(record)).ToSeq() + Stored(read);
        return (from bound in rows.MapM(Bound)
                from program in use(scope.Stream.Kernel(this))
                from textures in IO.lift(program.Value.Placed(MTLBindingType.Texture, Textures(written), Textures(read)))
                from buffers in IO.lift(program.Value.Placed(MTLBindingType.Buffer, Stored(written), bound.Map(static row => row.Buffer)))
                from encoded in Encoded(scope.Stream, program.Value, textures.Choose(static slot => slot.Held.Map(image => (slot.Binding, Held: image))).Strict(),
                    buffers.Filter(static slot => !slot.Held.IsEmpty).Strict(), bound.Bind(static row => row.Textures).Distinct().Strict())
                select encoded).Bracket();

        static Seq<Option<IMTLTexture>> Textures(Seq<KernelArgument> arguments) => arguments.Choose(static argument => argument is Option<IMTLTexture> texture ? Some(texture) : None).Strict();

        static Seq<KernelBuffer> Stored(Seq<KernelArgument> arguments) => arguments.Choose(static argument => argument is KernelBuffer rows ? Some(rows) : None).Strict();

        IO<(KernelBuffer Buffer, Seq<IMTLTexture> Textures)> Bound(KernelBuffer buffer)
            => buffer is BoundRecord { Handles.IsEmpty: false } record
                ? record.Handles.MapM(handle => scope.Texture(handle.Source)).Map(textures => {
                    byte[] bytes = record.Bytes.ToArray();
                    record.Handles.AsIterable().Iter((handle, index) => BinaryPrimitives.WriteUInt64LittleEndian(bytes.AsSpan(handle.Offset), textures[index].GpuResourceId.Impl));
                    return (new KernelBuffer(record with { Bytes = bytes }), textures);
                })
                : IO.pure((buffer, Seq<IMTLTexture>()));
    }

    private IO<Unit> Encoded(CommandStream stream, ComputeProgram program, Seq<(ProgramBinding Binding, IMTLTexture Held)> textures,
        Seq<(ProgramBinding Binding, KernelBuffer Held)> buffers, Seq<IMTLTexture> tables)
        => from images in textures.MapM(Viewed)
           let drawn = (textures.Find(static bound => bound.Binding.Written) || textures.Head).Map(static bound => bound.Held.DispatchSize)
           from size in IO.lift(Grid.Match(
               Some: grid => grid.Tiled ? drawn.Map(size => new MTLSize((size.Width - 1) / grid.Width + 1, (size.Height - 1) / grid.Height + 1, 1)) : Some(new MTLSize(grid.Width, grid.Height, grid.Depth)),
               None: () => drawn).ToFin(Fault.Of(MetalReason.Missing, (Function, nameof(Grid)))))
           let work = Work(textures.Map(static bound => bound.Held))
           from pieces in IO.lift(Pieces(stream, program, work, size))
           from arguments in buffers.MapM(bound => Argument(program.State.Device, bound.Held, bound.Binding.Slot))
           let touched = (textures.Map(static bound => ((IMTLResource)bound.Held, bound.Binding.Written))
               + buffers.Choose(static bound => bound.Held is BufferRange range ? Some(((IMTLResource)range.Buffer, bound.Binding.Written)) : None)
               + tables.Map(static table => ((IMTLResource)table, Written: false))).ToArray()
           let complete = textures.Filter(static slot => slot.Binding.Used).Count + buffers.Filter(static slot => slot.Binding.Used).Count == program.Required
           from issued in IO.lift(() => Issued(complete ? stream : stream.Settled(),
               work, program.State, pieces, images, tables, touched, arguments))
           select issued;

    private IO<(nuint Slot, IMTLTexture Held)> Viewed((ProgramBinding Binding, IMTLTexture Held) bound)
        => bound.Held.TextureType is MTLTextureType.k2D && bound.Binding.Layered
            ? use(IO.lift(() => Optional(bound.Held.CreateTextureView(bound.Held.PixelFormat, MTLTextureType.k2DArray, new NSRange(0, 1), new NSRange(0, 1)))
                .ToFin(Fault.Of(MetalReason.Refused, (Function, bound.Binding.Slot))))).Map(view => (bound.Binding.Slot, Held: view))
            : IO.pure((bound.Binding.Slot, bound.Held));

    private static IO<Action<IMTLComputeCommandEncoder>> Argument(IMTLDevice device, KernelBuffer held, nuint slot)
        => held switch {
            BoundRecord { Bytes: { Length: <= InlineBytes } bytes } => IO.pure<Action<IMTLComputeCommandEncoder>>(pass => Inline(pass, bytes.Span, slot)),
            BoundRecord { Bytes: var bytes } => use(IO.lift(() => Shared(device, bytes.Span))).Map<Action<IMTLComputeCommandEncoder>>(buffer => pass => pass.SetBuffer(buffer, 0, slot)),
            BufferRange range => IO.pure<Action<IMTLComputeCommandEncoder>>(pass => pass.SetBuffer(range.Buffer, range.Offset, slot)),
        };

    private static void Inline<T>(IMTLComputeCommandEncoder pass, ReadOnlySpan<T> values, nuint slot) where T : unmanaged {
        unsafe {
            fixed (T* start = values)
                pass.SetBytes((nint)start, (nuint)values.Length * (nuint)sizeof(T), slot);
        }
    }

    private static Fin<IMTLBuffer> Shared(IMTLDevice device, ReadOnlySpan<byte> bytes) {
        unsafe {
            fixed (byte* start = bytes)
                return Optional(device.CreateBuffer((nint)start, (nuint)bytes.Length, MTLResourceOptions.StorageModeShared)).ToFin(Fault.Of(MetalReason.Refused, (long)bytes.Length));
        }
    }

    private Fin<Unit> Issued(
        CommandStream stream, WorkKey work, IMTLComputePipelineState pipeline, Seq<(shading_kernel_origin Origin, MTLSize Grid, MTLSize Group, bool Grouped)> pieces,
        Seq<(nuint Slot, IMTLTexture Held)> textures, Seq<IMTLTexture> handles, (IMTLResource Resource, bool Written)[] touched, Seq<Action<IMTLComputeCommandEncoder>> arguments) {
        using NSAutoreleasePool pool = new();
        return pieces.FoldM(unit, (_, piece) => stream.Dispatching(work, Threads(piece.Grid) * (piece.Grouped ? Threads(piece.Group) : 1d), touched).Map(pass => {
            pass.InsertDebugSignpost(Function);
            pass.SetComputePipelineState(pipeline);
            arguments.Iter(argument => argument(pass));
            Inline(pass, [piece.Origin.x, piece.Origin.y, 0u], ShadingTypes.shading_grid_origin_slot);
            ignore(GroupBytes > 0 ? fun(() => pass.SetThreadgroupMemoryLength(((nuint)GroupBytes + 15) / 16 * 16, 0))() : unit);
            textures.Iter(bound => pass.SetTexture(bound.Held, bound.Slot));
            handles.Iter(resource => pass.UseResource(resource, MTLResourceUsage.Read));
            (piece.Grouped ? pass.DispatchThreadgroups : (Action<MTLSize, MTLSize>)pass.DispatchThreads)(piece.Grid, piece.Group);
            return unit;
        })).As();
    }

    // --- [GRID]

    private WorkKey Work(Seq<IMTLTexture> images) {
        XxHash128 settings = Constants.Fold(Parameters.Fold(new XxHash128(), static (held, record) => held.Bytes(record.Bytes.Span)),
            static (held, constant) => held.Integer(constant.Index).Integer(constant.Value));
        return new(Function, images.Tail.Fold(settings, (held, image) =>
            held.Integer((ulong)(16 * image.Width / images[0].Width)).Integer((ulong)(16 * image.Height / images[0].Height))).GetCurrentHashAsUInt128());
    }

    private Fin<Seq<(shading_kernel_origin Origin, MTLSize Grid, MTLSize Group, bool Grouped)>> Pieces(CommandStream stream, ComputeProgram program, WorkKey work, MTLSize size) {
        MTLSize one = new(1, 1, 1);
        bool collective = Grid.Exists(static stated => stated.Grouped);
        bool grouped = collective || program.State.RequiredThreadsPerThreadgroup.Width > 0;
        MTLSize threadgroup = Group(program.State, size, collective);
        MTLSize grid = grouped && !collective
            ? new((size.Width + threadgroup.Width - 1) / threadgroup.Width, (size.Height + threadgroup.Height - 1) / threadgroup.Height, (size.Depth + threadgroup.Depth - 1) / threadgroup.Depth)
            : size;
        MTLSize scale = grouped ? threadgroup : one;
        double threads = grid.Depth * (grouped ? Threads(threadgroup) : 1d);
        return size is not { Width: > 0, Height: > 0, Depth: > 0 }
            ? Seq<(shading_kernel_origin, MTLSize, MTLSize, bool)>()
            : (program.ReadsOrigin
                ? stream.Regions(work, (nuint)grid.Width, (nuint)grid.Height, grouped ? one : threadgroup, threads)
                : stream.Fits(work, (double)grid.Width * grid.Height * threads).Map(_ => Seq(MTLRegion.Create2D(0, 0, grid.Width, grid.Height)))).Map(regions => regions.Map(region => (
                    Origin: new shading_kernel_origin { x = (uint)(region.Origin.X * scale.Width), y = (uint)(region.Origin.Y * scale.Height) },
                    Grid: new MTLSize(region.Size.Width, region.Size.Height, grid.Depth), Group: threadgroup, Grouped: grouped)));
    }

    private static MTLSize Group(IMTLComputePipelineState pipeline, MTLSize grid, bool grouped) {
        MTLSize stated = pipeline.RequiredThreadsPerThreadgroup;
        nint most = nint.Min((nint)pipeline.MaxTotalThreadsPerThreadgroup, pipeline.Device.MaxThreadsPerThreadgroup.Width);
        nint lanes = (nint)pipeline.ThreadExecutionWidth;
        return (stated.Width > 0, grouped, grid) switch {
            (true, _, _) => stated,
            (_, true, _) => new(most, 1, 1),
            (_, _, { Depth: > 1 }) => new(8, nint.Clamp(most / 8, 1, 8), nint.Clamp(most / 64, 1, 4)),
            (_, _, { Height: > 1 }) => new(lanes, nint.Clamp(most / lanes, 1, 8), 1),
            _ => new(lanes, 1, 1),
        };
    }

    private static double Threads(MTLSize size) => (double)size.Width * size.Height * size.Depth;
}
