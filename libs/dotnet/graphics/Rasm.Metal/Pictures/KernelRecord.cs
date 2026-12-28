using System.Buffers.Binary;
using System.ComponentModel;
using System.IO.Hashing;
using System.Numerics;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text.Json;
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

internal sealed record ArgumentSlots(Action<nint, nuint, nuint> Bytes, Action<IMTLBuffer, nuint, nuint> Buffer) {
    internal static ArgumentSlots Of(IMTLComputeCommandEncoder pass) => new(pass.SetBytes, pass.SetBuffer);

    internal void Inline<T>(ReadOnlySpan<T> values, nuint slot) where T : unmanaged {
        fixed (T* start = values)
            Bytes((nint)start, (nuint)values.Length * (nuint)Unsafe.SizeOf<T>(), slot);
    }
}

// --- [KERNELS]

internal sealed record KernelRecord(Assembly Library, string Function, BoundRecord Record) {
    private const int InlineBytes = 4096;

    private static readonly FrozenDictionary<ShaderFunction, string> s_names = Enum.GetValues<ShaderFunction>()
        .ToFrozenDictionary(identity, static function => JsonNamingPolicy.SnakeCaseLower.ConvertName(function.ToString()));

    internal static Assembly Shaders { get; } = typeof(KernelRecord).Assembly;

    internal Seq<(int Index, uint Value)> Constants { get; init; } = [];
    internal Option<KernelGrid> Grid { get; init; }
    internal int GroupBytes { get; init; }

    // --- [RECORDS]

    internal static KernelRecord Of(PixelKernel kernel) => new(kernel.Library == typeof(PixelKernel).Assembly ? Shaders : kernel.Library, kernel.Entry, kernel.Record) { Constants = kernel.Constants };

    [Description("Steps of a shape for a kernel that binds no picture of distances")]
    internal static Fin<DistanceProgram> Plain(DistanceField field, Matrix3x2 frame)
        => DistanceProgram.Of(field, frame).Bind(static shape => Fault.Unless(shape.Distances.IsNone, ImagingReason.Unsupported, nameof(DistanceField.Traced)).Map(_ => shape));

    internal static Seq<BoundRecord> Walked(DistanceProgram shape) => shape.Steps.Map(static step => BoundRecord.Of(step)).Strict();

    internal static PixelKernel Kernel(ShaderFunction function) => new(Shaders, s_names[function]);

    // --- [ENCODING]

    internal IO<Unit> Encode(CommandStream stream, Seq<KernelArgument> written, Seq<KernelArgument> read, Seq<(int Buffer, int Offset, IMTLTexture Texture)> handles = default) {
        return (from program in use(stream.Kernel(this))
                from textures in IO.lift(Placed(program.Value, MTLBindingType.Texture, Textures(written), Textures(read)))
                from buffers in IO.lift(Placed(program.Value, MTLBindingType.Buffer, Stored(written), Arguments(Stored(read), handles)))
                from encoded in Encoded(stream, program.Value, textures.Choose(static bound => bound.Held.Map(image => (bound.Slot, Held: image))).Strict(), buffers, handles)
                select encoded).Bracket();

        static Fin<Seq<(nuint Slot, A Held)>> Placed<A>(ComputeProgram program, MTLBindingType type, Seq<A> written, Seq<A> read)
            => (program.Placed(type, written, Some(value: true)), program.Placed(type, read, Some(value: false))).Apply(static (targets, sources) => (targets + sources).Strict()).As();

        static Seq<Option<IMTLTexture>> Textures(Seq<KernelArgument> arguments) => arguments.Choose(static argument => argument is Option<IMTLTexture> texture ? Some(texture) : None).Strict();

        static Seq<KernelBuffer> Stored(Seq<KernelArgument> arguments) => arguments.Choose(static argument => argument is KernelBuffer rows ? Some(rows) : None).Strict();
    }

    internal Seq<KernelBuffer> Stated(Seq<KernelBuffer> rows) => Record.Bytes.IsEmpty ? rows : new KernelBuffer(Record).Cons(rows).Strict();

    private Seq<KernelBuffer> Arguments(Seq<KernelBuffer> rows, Seq<(int Buffer, int Offset, IMTLTexture Texture)> handles) {
        return Stated(rows).Map((buffer, index) => buffer is BoundRecord record && handles.Exists(handle => handle.Buffer == index)
            ? Written(record, record.Bytes.ToArray(), handles.Filter(handle => handle.Buffer == index)) : buffer).Strict();

        static KernelBuffer Written(BoundRecord record, byte[] bytes, Seq<(int Buffer, int Offset, IMTLTexture Texture)> handles) {
            handles.Iter(handle => BinaryPrimitives.WriteUInt64LittleEndian(bytes.AsSpan(handle.Offset), handle.Texture.GpuResourceId.Impl));
            return record with { Bytes = bytes };
        }
    }

    private IO<Unit> Encoded(
        CommandStream stream, ComputeProgram program, Seq<(nuint Slot, IMTLTexture Held)> textures, Seq<(nuint Slot, KernelBuffer Held)> buffers,
        Seq<(int Buffer, int Offset, IMTLTexture Texture)> handles)
        => from images in textures.MapM(bound => Viewed(program, bound))
           let drawn = (textures.Find(bound => program.Writes(MTLBindingType.Texture, bound.Slot)) || textures.Head).Map(static bound => bound.Held.DispatchSize)
           from size in IO.lift(Grid.Match(
               Some: grid => grid.Tiled ? drawn.Map(size => new MTLSize((size.Width - 1) / grid.Width + 1, (size.Height - 1) / grid.Height + 1, 1)) : Some(new MTLSize(grid.Width, grid.Height, grid.Depth)),
               None: () => drawn).ToFin(Fault.Of(MetalReason.Missing, (Function, nameof(Grid)))))
           let work = Work(textures.Map(static bound => bound.Held))
           from pieces in IO.lift(Pieces(stream, program, work, size))
           let stated = buffers.Filter(static bound => !bound.Held.IsEmpty).Strict()
           from arguments in stated.MapM(bound => Argument(program.State.Device, bound.Held, bound.Slot))
           let tables = handles.Map(static handle => handle.Texture).Distinct().Strict()
           let touched = (textures.Map(bound => ((IMTLResource)bound.Held, program.Writes(MTLBindingType.Texture, bound.Slot)))
               + stated.Choose(bound => bound.Held is BufferRange range ? Some(((IMTLResource)range.Buffer, program.Writes(MTLBindingType.Buffer, bound.Slot))) : None)
               + tables.Map(static table => ((IMTLResource)table, false))).ToArray()
           from issued in IO.lift(() => Issued(program.Bound(textures.Map(static bound => bound.Slot), stated.Map(static bound => bound.Slot)) ? stream : stream.Settled(),
               work, program.State, pieces, images, tables, touched, arguments))
           select issued;

    private IO<(nuint Slot, IMTLTexture Held)> Viewed(ComputeProgram program, (nuint Slot, IMTLTexture Held) bound)
        => bound.Held.TextureType is MTLTextureType.k2D && program.Layered(bound.Slot)
            ? use(IO.lift(() => Optional(bound.Held.CreateTextureView(bound.Held.PixelFormat, MTLTextureType.k2DArray, new NSRange(0, 1), new NSRange(0, 1)))
                .ToFin(Fault.Of(MetalReason.Refused, (Function, bound.Slot))))).Map(view => (bound.Slot, Held: view))
            : IO.pure(bound);

    private static IO<Action<ArgumentSlots>> Argument(IMTLDevice device, KernelBuffer held, nuint slot)
        => held switch {
            BoundRecord { Bytes: { Length: <= InlineBytes } bytes } => IO.pure<Action<ArgumentSlots>>(slots => slots.Inline(bytes.Span, slot)),
            BoundRecord { Bytes: var bytes } => use(IO.lift(() => Shared(device, bytes.Span))).Map<Action<ArgumentSlots>>(buffer => slots => slots.Buffer(buffer, 0, slot)),
            BufferRange range => IO.pure<Action<ArgumentSlots>>(slots => slots.Buffer(range.Buffer, range.Offset, slot)),
        };

    private static Fin<IMTLBuffer> Shared(IMTLDevice device, ReadOnlySpan<byte> bytes) {
        fixed (byte* start = bytes)
            return Optional(device.CreateBuffer((nint)start, (nuint)bytes.Length, MTLResourceOptions.StorageModeShared)).ToFin(Fault.Of(MetalReason.Refused, (long)bytes.Length));
    }

    private Fin<Unit> Issued(
        CommandStream stream, WorkKey work, IMTLComputePipelineState pipeline, Seq<(shading_kernel_origin Origin, MTLSize Grid, MTLSize Group, bool Grouped)> pieces,
        Seq<(nuint Slot, IMTLTexture Held)> textures, Seq<IMTLTexture> handles, (IMTLResource Resource, bool Written)[] touched, Seq<Action<ArgumentSlots>> arguments) {
        using NSAutoreleasePool pool = new();
        return pieces.FoldM(unit, (_, piece) => stream.Dispatching(work, Threads(piece.Grid) * (piece.Grouped ? Threads(piece.Group) : 1d), touched).Map(pass => {
            pass.InsertDebugSignpost(Function);
            pass.SetComputePipelineState(pipeline);
            ArgumentSlots slots = ArgumentSlots.Of(pass);
            arguments.Iter(argument => argument(slots));
            slots.Inline([piece.Origin.x, piece.Origin.y, 0u], ShadingTypes.shading_grid_origin_slot);
            ignore(GroupBytes > 0 ? fun(() => pass.SetThreadgroupMemoryLength((nuint)((GroupBytes + 15) / 16 * 16), 0))() : unit);
            textures.Iter(bound => pass.SetTexture(bound.Held, bound.Slot));
            handles.Iter(resource => pass.UseResource(resource, MTLResourceUsage.Read));
            (piece.Grouped ? pass.DispatchThreadgroups : (Action<MTLSize, MTLSize>)pass.DispatchThreads)(piece.Grid, piece.Group);
            return unit;
        })).As();
    }

    // --- [GRID]

    private WorkKey Work(Seq<IMTLTexture> images) {
        XxHash128 settings = Constants.Fold(Stated([]).Fold(new XxHash128(), static (held, buffer) => buffer is BoundRecord record ? held.Bytes(record.Bytes.Span) : held),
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
        double threads = (double)grid.Depth * (grouped ? Threads(threadgroup) : 1d);
        return size is not { Width: > 0, Height: > 0, Depth: > 0 }
            ? Seq<(shading_kernel_origin, MTLSize, MTLSize, bool)>()
            : (program.ReadsOrigin
                ? Fin.Succ(stream.Regions(work, (nuint)grid.Width, (nuint)grid.Height, grouped ? one : threadgroup, threads))
                : stream.Fits(work, (double)grid.Width * grid.Height * threads).Map(_ => Seq(MTLRegion.Create2D(0, 0, grid.Width, grid.Height)))).Map(regions => regions.Map(region => (
                    Origin: new shading_kernel_origin { x = (uint)(region.Origin.X * scale.Width), y = (uint)(region.Origin.Y * scale.Height) },
                    Grid: new MTLSize(region.Size.Width, region.Size.Height, grid.Depth), Group: threadgroup, Grouped: grouped)));
    }

    internal static MTLSize Group(IMTLComputePipelineState pipeline, MTLSize grid, bool grouped = false) {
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
