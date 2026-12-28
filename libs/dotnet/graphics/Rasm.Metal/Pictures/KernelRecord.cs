using System.Buffers.Binary;
using System.ComponentModel;
using System.Drawing;
using System.IO.Hashing;
using System.Numerics;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text.Json;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Passes;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;
using Rasm.Storage.Digests;
using Rasm.Traversals;

namespace Rasm.Metal.Pictures;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ARGUMENTS]

internal readonly union KernelSource(Picture, MPSImage, PixelFrame, Fin<PixelFrame>, Lut3D, Lut1D, KernelVolume);

internal readonly record struct BufferRange(IMTLBuffer Buffer, nuint Offset = 0);

internal readonly union KernelBuffer(BoundRecord<KernelSource>, BufferRange) {
    internal bool IsEmpty => this is BoundRecord<KernelSource> { Bytes.IsEmpty: true };
}

internal readonly union KernelArgument(Option<IMTLTexture>, KernelBuffer);

internal sealed record ArgumentSlots(Action<nint, nuint, nuint> Bytes, Action<IMTLBuffer, nuint, nuint> Buffer) {
    internal static ArgumentSlots Of(IMTLComputeCommandEncoder pass) => new(pass.SetBytes, pass.SetBuffer);

    internal static ArgumentSlots Of(IMTLRenderCommandEncoder pass) => new(pass.SetFragmentBytes, pass.SetFragmentBuffer);

    internal void Inline<T>(ReadOnlySpan<T> values, nuint slot) where T : unmanaged {
        fixed (T* start = values)
            Bytes((nint)start, (nuint)values.Length * (nuint)Unsafe.SizeOf<T>(), slot);
    }
}

// --- [KERNELS]

internal sealed record KernelRecord(Assembly Library, string Function, BoundRecord<KernelSource> Record) {
    private const int InlineBytes = 4096;
    private const string StepPrefix = "imaging_";

    private static readonly FrozenDictionary<ShaderFunction, string> s_names = Enum.GetValues<ShaderFunction>()
        .ToFrozenDictionary(identity, static function => JsonNamingPolicy.SnakeCaseLower.ConvertName(function.ToString()));

    internal static Assembly Shaders { get; } = typeof(KernelRecord).Assembly;

    internal static Seq<string> Names { get; } = toSeq(s_names.Values).Strict();

    internal static Picture Clear { get; } = Picture.Table([Vector4.Zero]).ThrowIfFail();

    internal Seq<KernelBuffer> Buffers { get; init; } = [];
    internal Seq<(int Index, uint Value)> Constants { get; init; } = [];
    internal Seq<(Assembly Library, string Function)> Steps { get; init; } = [];
    internal Option<KernelGrid> Grid { get; init; }
    internal int GroupBytes { get; init; }

    private string StepName => Library != Shaders || Function.StartsWith(StepPrefix, StringComparison.Ordinal) ? Function : string.Concat(StepPrefix, Function);

    internal string Name => Steps.IsEmpty ? Function : string.Join(' ', Steps.Map(static step => step.Function));

    internal KernelRecord(ShaderFunction function) : this(Shaders, s_names[function], new(default, [])) { }

    // --- [RECORDS]

    internal static KernelRecord Of<T>(T record) where T : unmanaged => new(Shaders, PixelKernel.Named(typeof(T)), BoundRecord.Of<T, KernelSource>(record));

    internal static KernelRecord Of<T>(Func<Func<KernelSource, metal_table_texture>, T> record) where T : unmanaged
        => new(Shaders, PixelKernel.Named(typeof(T)), BoundRecord.Of<T, KernelSource>(bind => record(source => bind(source))));

    internal static Fin<KernelRecord> Of(PixelKernel kernel)
        => Sources(kernel.Record).Map(record => new KernelRecord(kernel.Library == typeof(PixelKernel).Assembly ? Shaders : kernel.Library, kernel.Entry, record) { Constants = kernel.Constants });

    internal static Fin<BoundRecord<KernelSource>> Sources(BoundRecord<KernelResource> record)
        => record.Handles.Traverse(static handle => (handle.Source switch {
            Picture picture => Fin.Succ<KernelSource>(picture),
            KernelVolume volume => Fin.Succ<KernelSource>(volume),
            var other => Fault.Of(ImagingReason.Unsupported, other.GetType()),
        }).Map(source => (handle.Offset, Source: source))).As().Map(handles => new BoundRecord<KernelSource>(record.Bytes, handles.Strict()));

    internal static KernelBuffer Rows<T>(params ReadOnlySpan<T> rows) where T : unmanaged => new BoundRecord<KernelSource>(MemoryMarshal.AsBytes(rows).ToArray(), []);

    [Description("Works over a shape, whose header stands in the record and whose steps stand behind it")]
    internal static Fin<KernelRecord> Shaped(DistanceField field, Matrix3x2 frame, Func<metal_field_program_parameters, KernelRecord> record)
        => Plain(field, frame).Map(shape => (Head: record(shape.Header), Steps: Walked(shape))).Map(static drawn => drawn.Head with { Record = drawn.Head.Record.Followed(drawn.Steps) });

    [Description("Steps of a shape for a kernel that binds no picture of distances")]
    internal static Fin<DistanceProgram> Plain(DistanceField field, Matrix3x2 frame)
        => DistanceProgram.Of(field, frame).Bind(static shape => Fault.Unless(shape.Distances.IsNone, ImagingReason.Unsupported, nameof(DistanceField.Traced)).Map(_ => shape));

    internal static Seq<BoundRecord<KernelSource>> Walked(DistanceProgram shape) => shape.Steps.Map(static step => BoundRecord.Of<metal_field_instruction_parameters, KernelSource>(step)).Strict();

    [Description("Steps run as one program. In a window of a larger picture each counts its place from the first pixel of that picture")]
    internal static KernelRecord Stitched(Seq<KernelRecord> steps, Option<(PixelExtent Extent, Point Origin)> window = default)
        => new KernelRecord(ShaderFunction.ImagingColorProgram).Followed(steps) with {
            Buffers = [Rows(new imaging_color_part { origin = window.Corner, whole = window.Size })],
            Steps = steps.Map(static step => (step.Library, step.StepName)).Strict(),
        };

    internal static PixelKernel Kernel(ShaderFunction function) => new(Shaders, s_names[function]);

    internal static PixelKernel Kernel<T>(T record, ShaderFunction function) where T : unmanaged => PixelKernel.Of(record) with { Library = Shaders, Entry = s_names[function] };

    internal static Work.Kernel Dispatch(KernelRecord record, params Seq<KernelSource> reads) => new(record, reads);

    internal static Work.Kernel Dispatch<T>(T record, params Seq<KernelSource> reads) where T : unmanaged => new(Of(record), reads);

    internal static Work.Kernel Dispatch<T>(Func<Func<KernelSource, metal_table_texture>, T> record, params Seq<KernelSource> reads) where T : unmanaged => new(Of(record), reads);

    internal KernelRecord Called(ShaderFunction function) => this with { Library = Shaders, Function = s_names[function] };

    internal KernelRecord Followed(params Seq<KernelRecord> steps) => this with { Record = Record.Followed(steps.Map(static step => step.Record)) };

    internal KernelRecord Joined<T>(params ReadOnlySpan<T> rows) where T : unmanaged => this with { Record = Record.Joined(rows) };

    // --- [ENCODING]

    internal IO<Unit> Encode(
        CommandStream stream, Seq<Option<IMTLTexture>> textures, Seq<(int Buffer, int Offset, IMTLTexture Texture)> handles = default, Option<MTLRegion> coverage = default)
        => (from program in use(stream.Kernel(this))
            from buffers in IO.lift(program.Value.Placed(MTLBindingType.Buffer, Arguments(Buffers, handles)))
            from encoded in Encoded(stream, program.Value, textures.Map(static (texture, index) => texture.Map(image => (Slot: (nuint)index, Held: image))).Choose(identity).Strict(),
                buffers, handles, coverage)
            select encoded).Bracket();

    internal IO<Unit> Encode(CommandStream stream, Seq<KernelArgument> written, Seq<KernelArgument> read, Seq<(int Buffer, int Offset, IMTLTexture Texture)> handles = default) {
        return (from program in use(stream.Kernel(this))
                from textures in IO.lift(Placed(program.Value, MTLBindingType.Texture, Textures(written), Textures(read)))
                from buffers in IO.lift(Placed(program.Value, MTLBindingType.Buffer, Stored(written), Arguments(Stored(read), handles)))
                from encoded in Encoded(stream, program.Value, textures.Choose(static bound => bound.Held.Map(image => (bound.Slot, Held: image))).Strict(), buffers, handles, None)
                select encoded).Bracket();

        static Fin<Seq<(nuint Slot, A Held)>> Placed<A>(ComputeProgram program, MTLBindingType type, Seq<A> written, Seq<A> read)
            => (program.Placed(type, written, Some(value: true)), program.Placed(type, read, Some(value: false))).Apply(static (targets, sources) => (targets + sources).Strict()).As();

        static Seq<Option<IMTLTexture>> Textures(Seq<KernelArgument> arguments) => arguments.Choose(static argument => argument is Option<IMTLTexture> texture ? Some(texture) : None).Strict();

        static Seq<KernelBuffer> Stored(Seq<KernelArgument> arguments) => arguments.Choose(static argument => argument is KernelBuffer rows ? Some(rows) : None).Strict();
    }

    internal Seq<KernelBuffer> Stated(Seq<KernelBuffer> rows) => Record.Bytes.IsEmpty ? rows : new KernelBuffer(Record).Cons(rows).Strict();

    private Seq<KernelBuffer> Arguments(Seq<KernelBuffer> rows, Seq<(int Buffer, int Offset, IMTLTexture Texture)> handles) {
        return Stated(rows).Map((buffer, index) => buffer is BoundRecord<KernelSource> record && handles.Exists(handle => handle.Buffer == index)
            ? Written(record, record.Bytes.ToArray(), handles.Filter(handle => handle.Buffer == index)) : buffer).Strict();

        static KernelBuffer Written(BoundRecord<KernelSource> record, byte[] bytes, Seq<(int Buffer, int Offset, IMTLTexture Texture)> handles) {
            handles.Iter(handle => BinaryPrimitives.WriteUInt64LittleEndian(bytes.AsSpan(handle.Offset), handle.Texture.GpuResourceId.Impl));
            return record with { Bytes = bytes };
        }
    }

    private IO<Unit> Encoded(
        CommandStream stream, ComputeProgram program, Seq<(nuint Slot, IMTLTexture Held)> textures, Seq<(nuint Slot, KernelBuffer Held)> buffers,
        Seq<(int Buffer, int Offset, IMTLTexture Texture)> handles, Option<MTLRegion> coverage)
        => from images in textures.MapM(bound => Viewed(program, bound))
           let drawn = (textures.Find(bound => program.Writes(MTLBindingType.Texture, bound.Slot)) || textures.Head).Map(static bound => bound.Held.DispatchSize)
           from region in IO.lift((coverage || Grid.Match(
               Some: grid => grid.Tiled ? drawn.Map(size => new MTLSize((size.Width - 1) / grid.Width + 1, (size.Height - 1) / grid.Height + 1, 1)) : Some(new MTLSize(grid.Width, grid.Height, grid.Depth)),
               None: () => drawn).Map(static size => new MTLRegion(default, size))).ToFin(Fault.Of(MetalReason.Missing, (Name, nameof(Grid)))))
           let work = Work(textures.Map(static bound => bound.Held))
           from pieces in IO.lift(Pieces(stream, program, work, region))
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
                .ToFin(Fault.Of(MetalReason.Refused, (Name, bound.Slot))))).Map(view => (bound.Slot, Held: view))
            : IO.pure(bound);

    [Description("Draws the color program of this record over a texture that can only be rendered to")]
    internal IO<Unit> Draw(
        CommandStream stream, IMTLTexture destination, IMTLTexture source, Seq<(int Buffer, int Offset, IMTLTexture Texture)> handles = default, Option<MTLRegion> coverage = default) {
        MTLRegion covered = coverage.IfNone(new MTLRegion(default, destination.DispatchSize));
        WorkKey work = Work([source]);
        Seq<IMTLTexture> tables = handles.Map(static handle => handle.Texture).Distinct().Strict();
        return (from pipeline in use(stream.Drawing(Called(ShaderFunction.ImagingColorProgramDrawn), destination.PixelFormat))
                from arguments in Arguments(Buffers, handles).Map(static (held, slot) => (Held: held, Slot: (nuint)slot)).MapM(bound => Argument(destination.Device, bound.Held, bound.Slot))
                from drawn in stream.Regions(work, (nuint)covered.Size.Width, (nuint)covered.Size.Height, new MTLSize(1, 1, 1)).IterM(piece => Drawn(piece, pipeline.Value, arguments))
                select drawn).Bracket();

        IO<Unit> Drawn(MTLRegion piece, IMTLRenderPipelineState pipeline, Seq<Action<ArgumentSlots>> arguments) {
            MTLLoadAction load = (piece.Size.Width, piece.Size.Height) == ((nint)destination.Width, (nint)destination.Height) ? MTLLoadAction.DontCare : MTLLoadAction.Load;
            return CommandStream.Encoded(() => stream.Drawing(work, (double)piece.Size.Width * piece.Size.Height, destination, load), pass => {
                ArgumentSlots slots = ArgumentSlots.Of(pass);
                pass.InsertDebugSignpost(work.Function);
                pass.SetRenderPipelineState(pipeline);
                pass.SetScissorRect(new MTLScissorRect((nuint)(covered.Origin.X + piece.Origin.X), (nuint)(covered.Origin.Y + piece.Origin.Y),
                    (nuint)piece.Size.Width, (nuint)piece.Size.Height));
                arguments.Iter(argument => argument(slots));
                pass.SetFragmentTexture(source, 1);
                tables.Iter(texture => pass.UseResource(texture, MTLResourceUsage.Read, MTLRenderStages.Fragment));
                pass.DrawPrimitives(MTLPrimitiveType.Triangle, 0, 3);
            }, work.Function);
        }
    }

    private static IO<Action<ArgumentSlots>> Argument(IMTLDevice device, KernelBuffer held, nuint slot)
        => held switch {
            BoundRecord<KernelSource> { Bytes: { Length: <= InlineBytes } bytes } => IO.pure<Action<ArgumentSlots>>(slots => slots.Inline(bytes.Span, slot)),
            BoundRecord<KernelSource> { Bytes: var bytes } => use(IO.lift(() => Shared(device, bytes.Span))).Map<Action<ArgumentSlots>>(buffer => slots => slots.Buffer(buffer, 0, slot)),
            BufferRange range => IO.pure<Action<ArgumentSlots>>(slots => slots.Buffer(range.Buffer, range.Offset, slot)),
        };

    private static Fin<IMTLBuffer> Shared(IMTLDevice device, ReadOnlySpan<byte> bytes) {
        fixed (byte* start = bytes)
            return Optional(device.CreateBuffer((nint)start, (nuint)bytes.Length, MTLResourceOptions.StorageModeShared)).ToFin(Fault.Of(MetalReason.Refused, (long)bytes.Length));
    }

    private Fin<Unit> Issued(
        CommandStream stream, WorkKey work, IMTLComputePipelineState pipeline, Seq<(metal_grid_origin Origin, MTLSize Grid, MTLSize Group, bool Grouped)> pieces,
        Seq<(nuint Slot, IMTLTexture Held)> textures, Seq<IMTLTexture> handles, (IMTLResource Resource, bool Written)[] touched, Seq<Action<ArgumentSlots>> arguments) {
        using NSAutoreleasePool pool = new();
        return pieces.FoldM(unit, (_, piece) => stream.Dispatching(work, Threads(piece.Grid) * (piece.Grouped ? Threads(piece.Group) : 1d), touched).Map(pass => {
            pass.InsertDebugSignpost(Name);
            pass.SetComputePipelineState(pipeline);
            ArgumentSlots slots = ArgumentSlots.Of(pass);
            arguments.Iter(argument => argument(slots));
            slots.Inline([piece.Origin.x, piece.Origin.y, 0u], ShadingTypes.grid_origin_slot);
            ignore(GroupBytes > 0 ? fun(() => pass.SetThreadgroupMemoryLength((nuint)((GroupBytes + 15) / 16 * 16), 0))() : unit);
            textures.Iter(bound => pass.SetTexture(bound.Held, bound.Slot));
            handles.Iter(resource => pass.UseResource(resource, MTLResourceUsage.Read));
            (piece.Grouped ? pass.DispatchThreadgroups : (Action<MTLSize, MTLSize>)pass.DispatchThreads)(piece.Grid, piece.Group);
            return unit;
        })).As();
    }

    // --- [GRID]

    private WorkKey Work(Seq<IMTLTexture> images) {
        XxHash128 settings = Constants.Fold(Stated(Buffers).Fold(new XxHash128(), static (held, buffer) => buffer is BoundRecord<KernelSource> record ? held.Bytes(record.Bytes.Span) : held),
            static (held, constant) => held.Integer(constant.Index).Integer(constant.Value));
        return new(Name, images.Tail.Fold(settings, (held, image) =>
            held.Integer((ulong)(16 * image.Width / images[0].Width)).Integer((ulong)(16 * image.Height / images[0].Height))).GetCurrentHashAsUInt128());
    }

    private Fin<Seq<(metal_grid_origin Origin, MTLSize Grid, MTLSize Group, bool Grouped)>> Pieces(CommandStream stream, ComputeProgram program, WorkKey work, MTLRegion coverage) {
        MTLSize size = coverage.Size;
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
            ? Seq<(metal_grid_origin, MTLSize, MTLSize, bool)>()
            : from origin in Fault.Unless(coverage.Origin.Z is 0 && (program.ReadsOrigin || (coverage.Origin.X, coverage.Origin.Y) == (0, 0)), MetalReason.Unsupported, (Name, coverage.Origin))
              from regions in program.ReadsOrigin
                  ? Fin.Succ(stream.Regions(work, (nuint)grid.Width, (nuint)grid.Height, grouped ? one : threadgroup, threads))
                  : stream.Fits(work, (double)grid.Width * grid.Height * threads).Map(_ => Seq(MTLRegion.Create2D(0, 0, grid.Width, grid.Height)))
              select regions.Map(region => (
                  Origin: new metal_grid_origin {
                      x = (uint)(coverage.Origin.X + region.Origin.X * scale.Width), y = (uint)(coverage.Origin.Y + region.Origin.Y * scale.Height),
                  },
                  Grid: new MTLSize(region.Size.Width, region.Size.Height, grid.Depth), Group: threadgroup, Grouped: grouped));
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
