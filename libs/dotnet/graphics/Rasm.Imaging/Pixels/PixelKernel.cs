using System.Collections.Generic;
using System.ComponentModel;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text.Json;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Shading;

namespace Rasm.Imaging.Pixels;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [RESOURCES]

[Description("Texture or buffer a GPU package holds. A version names its content, and work made from it is then kept for reuse")]
public interface IGpuResource {
    public Option<UInt128> Version { get; }
}

[Description("What a kernel reads: a picture, rows of a buffer or a volume. Picture.Table makes a picture of numbers a kernel looks up")]
public closed class KernelResource {
    private sealed class Absent : KernelResource;

    [Description("A texture left out on purpose, which the shader finds with is_null_texture")]
    public static KernelResource Unbound { get; } = new Absent();

    [Description("This picture, or the texture left out where there is none")]
    public static KernelResource Of(Option<Picture> picture) => picture.Map(static held => (KernelResource)held).IfNone(Unbound);
}

public closed class KernelRows(int count, int stride) : KernelResource {
    public int Count { get; } = count;
    public int Stride { get; } = stride;

    public sealed class Stated : KernelRows {
        public BoundRecord Record { get; }

        internal Stated(BoundRecord record, int stride) : base(record.Bytes.Length / stride, stride) => Record = record;
    }

    public sealed class Written : KernelRows {
        public KernelRun Run { get; }
        public int Output { get; }

        internal Written(KernelRun run, int output, int count, int stride) : base(count, stride) => (Run, Output) = (run, output);
    }

    public sealed class Held(IGpuResource resource, int count, int stride, long offset = 0L) : KernelRows(count, stride) {
        public IGpuResource Resource { get; } = resource;
        public long Offset { get; } = offset;
    }

    [Description("Rows known by a key and opened as they are drawn, in the way of KernelVolume.Deferred")]
    public sealed class Deferred(UInt128 key, int count, int stride, IO<IGpuResource> opened) : KernelRows(count, stride) {
        public UInt128 Key { get; } = key;
        public IO<IGpuResource> Opened { get; } = opened;
    }

    public static KernelRows Of<T>(params ReadOnlySpan<T> rows) where T : unmanaged => new Stated(new(MemoryMarshal.AsBytes(rows).ToArray(), []), Unsafe.SizeOf<T>());

    [Description("Rows whose texture fields come from the function each is handed, as for a record")]
    public static KernelRows Of<TRow, T>(Seq<TRow> rows, Func<Func<KernelResource, KernelHandle>, TRow, T> stated) where T : unmanaged
        => new Stated(BoundRecord.Stacked(rows.Map(row => BoundRecord.Of<T>(bind => stated(bind, row)))), Unsafe.SizeOf<T>());

    [Description("Their values, once what writes them has run. A renderer reads them in one pass with the measurements they are combined with")]
    public Reading<ReadOnlyMemory<T>> Read<T>() where T : unmanaged
        => new(this is Stated ? [] : [this], found => Fault.Unless(Stride == Unsafe.SizeOf<T>(), ImagingReason.Mismatch, (typeof(T), Stride))
            .Bind(_ => this is Stated stated ? Fin.Succ<object>(stated.Record.Bytes) : found(this))
            .Bind(Fin<ReadOnlyMemory<T>> (bytes) => bytes is ReadOnlyMemory<byte> held ? held.Cast<byte, T>() : Fault.Of(ImagingReason.Mismatch, (typeof(T), Count))));
}

public closed class KernelVolume : KernelResource {
    public sealed class Written : KernelVolume {
        public KernelRun Run { get; }
        public int Output { get; }

        internal Written(KernelRun run, int output) => (Run, Output) = (run, output);
    }

    public sealed class Held(IGpuResource resource) : KernelVolume {
        public IGpuResource Resource { get; } = resource;
    }

    [Description("Cells known by a key, opened once something that reads them is drawn and let go as its commands end. Equal keys hold equal cells. Commands a host lends never wait, so they take cells that stand already")]
    public sealed class Deferred(UInt128 key, IO<IGpuResource> opened) : KernelVolume {
        public UInt128 Key { get; } = key;
        public IO<IGpuResource> Opened { get; } = opened;
    }
}

// --- [KERNELS]

public readonly record struct KernelHandle {
    internal ulong Place { get; init; }

    public static implicit operator shading_texture_table(KernelHandle bound) => new() { handle = bound.Place };

    public static implicit operator shading_texture_volume(KernelHandle bound) => new() { handle = bound.Place };
}

public sealed record BoundRecord(ReadOnlyMemory<byte> Bytes, Seq<(int Offset, KernelResource Source)> Handles) {
    private static class Slots<T> where T : unmanaged {
        internal static readonly Seq<int> s_offsets = Within(typeof(T)).Map(static slot => slot.Shift + (slot.Path.IsEmpty ? 0 : Offset([.. slot.Path]))).Strict();

        private static int Offset(FieldInfo[] path) {
            object boxed = default(T);
            TypedReference slot = TypedReference.MakeTypedReference(boxed, path);
            ref byte start = ref Unsafe.As<T, byte>(ref Unsafe.Unbox<T>(boxed));
            return (int)(path[^1].FieldType == typeof(shading_texture_table)
                ? Unsafe.ByteOffset(ref start, ref Unsafe.As<shading_texture_table, byte>(ref __refvalue(slot, shading_texture_table)))
                : Unsafe.ByteOffset(ref start, ref Unsafe.As<shading_texture_volume, byte>(ref __refvalue(slot, shading_texture_volume))));
        }
    }

    private static int HeaderSize => Unsafe.SizeOf<parameter_step>();

    private static int Aligned(int size) => checked((size + HeaderSize - 1) / HeaderSize * HeaderSize);

    public static BoundRecord Of<T>(T record) where T : unmanaged => new(MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in record)).ToArray(), []);

    [Description("Record whose texture fields come from the function it is handed, which takes a picture or a volume and answers a handle for the field")]
    public static BoundRecord Of<T>(Func<Func<KernelResource, KernelHandle>, T> record) where T : unmanaged {
        List<KernelResource> sources = [with(Slots<T>.s_offsets.Count)];
        BoundRecord stated = Of<T>(record(source => {
            sources.Add(source);
            return new KernelHandle { Place = (ulong)sources.Count };
        }));
        return stated with {
            Handles = (from offset in Slots<T>.s_offsets
                       let place = MemoryMarshal.Read<ulong>(stated.Bytes.Span[offset..])
                       where place is not 0UL
                       select (Offset: offset, Source: sources[(int)place - 1])).Strict(),
        };
    }

    [Description("Records one after another with nothing between, as the rows of an array")]
    public static BoundRecord Stacked(Seq<BoundRecord> rows) {
        Seq<BoundRecord> stated = rows.Strict();
        byte[] bytes = new byte[stated.Fold(0, static (size, row) => checked(size + row.Bytes.Length))];
        return new(bytes, stated.Fold((Offset: 0, Handles: Seq<(int Offset, KernelResource Source)>()), (held, row) => {
            row.Bytes.Span.CopyTo(bytes.AsSpan(held.Offset));
            return (held.Offset + row.Bytes.Length, held.Handles + row.Handles.Map(handle => (Offset: held.Offset + handle.Offset, handle.Source)));
        }).Handles.Strict());
    }

    [Description("This record with others after it, each behind a header that states its length")]
    public BoundRecord Followed(params Seq<BoundRecord> steps) {
        Seq<BoundRecord> stated = steps.Strict();
        byte[] bytes = Extended(stated.Fold(0, static (size, step) => checked(size + HeaderSize + Aligned(step.Bytes.Length))));
        return new(bytes, stated.Fold((Offset: Aligned(Bytes.Length), Handles), (held, step) => {
            int stride = HeaderSize + Aligned(step.Bytes.Length);
            int body = held.Offset + HeaderSize;
            MemoryMarshal.Write(bytes.AsSpan(held.Offset), new parameter_step { stride = (uint)stride });
            step.Bytes.Span.CopyTo(bytes.AsSpan(body));
            return (held.Offset + stride, held.Handles + step.Handles.Map(handle => (Offset: body + handle.Offset, handle.Source)));
        }).Handles.Strict());
    }

    [Description("This record with plain rows after it, for a kernel that reads them as an array behind its record")]
    public BoundRecord Joined<T>(ReadOnlySpan<T> rows) where T : unmanaged {
        ReadOnlySpan<byte> added = MemoryMarshal.AsBytes(rows);
        byte[] bytes = Extended(added.Length);
        added.CopyTo(bytes.AsSpan(Aligned(Bytes.Length)));
        return this with { Bytes = bytes };
    }

    private byte[] Extended(int size) {
        byte[] bytes = new byte[checked(Aligned(Bytes.Length) + size)];
        Bytes.Span.CopyTo(bytes);
        return bytes;
    }

    private static Seq<(Seq<FieldInfo> Path, int Shift)> Within(Type type)
        => type switch {
            _ when type == typeof(shading_texture_table) || type == typeof(shading_texture_volume) => [([], 0)], { IsPrimitive: true } or { IsEnum: true } => [],
            _ when type.GetCustomAttribute<InlineArrayAttribute>() is { Length: var length }
                && type.GetFields(BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic) is [var element] =>
                from slot in Within(element.FieldType)
                let path = element.Cons(slot.Path)
                let stride = RuntimeHelpers.SizeOf(element.FieldType.TypeHandle)
                from index in toSeq(Range(0, length))
                select (path, slot.Shift + index * stride),
            _ => toSeq(type.GetFields(BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic)).Bind(static field => Within(field.FieldType)
                .Map(slot => (field.Cons(slot.Path), slot.Shift))),
        };
}

[Description("Function of a compiled Metal library with the record it reads. Its textures and buffers find their slots in the order they are stated. "
    + "A stitchable one takes a color, its pixel, the first pixel and the size of the whole picture, and a step header with its record behind, and runs in one pass with the color steps around it")]
public sealed record PixelKernel(Assembly Library, string Entry) {
    private const string Suffix = "_parameters";
    private const string Prefix = "metal_";

    private static readonly ConditionalWeakTable<Type, string> s_names = [];

    public BoundRecord Record { get; init; } = new(default, []);
    public Seq<KernelResource> Reads { get; init; } = [];
    public Seq<(int Index, uint Value)> Constants { get; init; } = [];

    // --- [RECORDS]

    [Description("Kernel named after its record in snake case, from the library beside the record")]
    public static PixelKernel Of<T>(T record) where T : unmanaged => new(typeof(T).Assembly, Named(typeof(T))) { Record = BoundRecord.Of<T>(record) };

    public static PixelKernel Of<T>(Func<Func<KernelResource, KernelHandle>, T> record) where T : unmanaged
        => new(typeof(T).Assembly, Named(typeof(T))) { Record = BoundRecord.Of<T>(record) };

    public PixelKernel Followed(params Seq<PixelKernel> steps) => this with { Record = Record.Followed(steps.Map(static step => step.Record)) };

    public PixelKernel Joined<T>(params ReadOnlySpan<T> rows) where T : unmanaged => this with { Record = Record.Joined(rows) };

    // --- [NAMES]

    public static string Named(Type record)
        => s_names.GetValue(record, static type => JsonNamingPolicy.SnakeCaseLower.ConvertName(type.Name) switch {
            var name when name.EndsWith(Suffix, StringComparison.Ordinal) => name[(name.StartsWith(Prefix, StringComparison.Ordinal) ? Prefix.Length : 0)..^Suffix.Length],
            var name => name,
        });

    // --- [PICTURES]

    public Picture Drawn(PixelExtent extent, params Seq<KernelResource> reads) => new KernelRun(this with { Reads = reads }, new KernelOutput.Picture(extent)).Picture();
}

[Description("How often a kernel runs. Without one it runs once for each pixel of the first picture it writes, or reads where it writes none")]
public sealed record KernelGrid {
    public int Width { get; }
    public int Height { get; }
    public int Depth { get; }
    public bool Grouped { get; }
    public bool Tiled { get; }

    private KernelGrid(int width, int height, int depth, bool grouped, bool tiled = false) => (Width, Height, Depth, Grouped, Tiled) = (width, height, depth, grouped, tiled);

    [Description("So many threads")]
    public static KernelGrid Threads(int width, int height = 1, int depth = 1) => new(width, height, depth, grouped: false);

    [Description("So many threadgroups of the size the kernel was compiled for")]
    public static KernelGrid Groups(int width, int height = 1, int depth = 1) => new(width, height, depth, grouped: true);

    [Description("One threadgroup for each tile of so many pixels")]
    public static KernelGrid Tiles(int width, int height) => new(width, height, 1, grouped: true, tiled: true);
}

[Description("What a kernel writes: a picture, a volume or rows of its own, or a resource it changes in place")]
public closed record KernelOutput {
    public sealed record Picture(Option<PixelExtent> Extent = default, int Channels = 4) : KernelOutput {
        [Description("Picture whose size this one takes where no extent is stated. The kernel need not read it")]
        public Option<Imaging.Picture> Like { get; init; }
    }

    public sealed record Volume(PixelExtent Extent, int Depth, int Channels = 4) : KernelOutput;

    public sealed record Rows(int Count, int Stride) : KernelOutput {
        public static Rows Of<T>(int count) where T : unmanaged => new(count, Unsafe.SizeOf<T>());
    }

    public sealed record Updated(KernelResource Prior) : KernelOutput;
}

[Description("Planner a native library exports, which divides one operation into kernels. What it reads and writes takes the numbers its roles have")]
public sealed record KernelPlan(
    [property: Description("Assembly whose metallib of the same name holds the kernels the plan names")] Assembly Library,
    [property: Description("Address of a function with the signature of scheduling_planner, in a library that stays loaded")] nint Planner,
    [property: Description("Size of the picture the operation is about")] PixelExtent Size,
    [property: Description("Address of the settings the planner reads, and what keeps them in place until they are read")] Func<(nint Address, IDisposable Owner)> Record) {
    public Seq<(uint Role, KernelResource Resource)> Reads { get; init; } = [];

    [Description("Roles of the pictures it reads with their smaller copies, as one that is seen from afar")]
    public Seq<uint> Mipmapped { get; init; } = [];

    [Description("What the settings or the rows it reads name by address alone, as the buffers of a mesh")]
    public Seq<KernelResource> Reached { get; init; } = [];

    [Description("Role of each output of the run, in their order. A picture without an extent takes the size and format the planner gives it")]
    public Seq<uint> Writes { get; init; } = [];

    [Description("Names what the settings hold, so a picture made from them is kept for reuse. None makes it again each time")]
    public Option<UInt128> Version { get; init; }

    [Description("Names what the planner keeps from frame to frame. None starts each frame anew")]
    public Option<object> Kept { get; init; }
}

public readonly union KernelWork(PixelKernel, KernelPlan);

[Description("One run of a kernel or a plan. Each output is what a later kernel or picture reads, and one run serves all its readers")]
public sealed class KernelRun(KernelWork work, params Seq<KernelOutput> outputs) {
    public KernelWork Work { get; } = work;
    public Seq<KernelOutput> Outputs { get; } = outputs.Strict();

    public Seq<KernelResource> Reads => Work switch { PixelKernel kernel => kernel.Reads, KernelPlan plan => plan.Reads.Map(static read => read.Resource) + plan.Reached };

    [Description("What computes, whatever numbers it computes with")]
    public object Function => Work switch { PixelKernel kernel => (kernel.Library, kernel.Entry), KernelPlan plan => (plan.Library, plan.Planner) };

    public Option<KernelGrid> Grid { get; init; }
    public int GroupBytes { get; init; }

    public Picture Picture(int output = 0) => new Picture.Kernel(this, output);

    [Description("A picture of numbers, which nothing takes for a color")]
    public Picture Values(int output = 0, bool whole = false) => new Picture.Kernel(this, output) { Stated = new PixelContent.Values { Whole = whole } };

    public KernelVolume Volume(int output = 0) => new KernelVolume.Written(this, output);

    public KernelRows Rows(int output = 0) {
        (int count, int stride) = Outputs.At(output).Map(Shape).IfNone((0, 0));
        return new KernelRows.Written(this, output, count, stride);

        static (int Count, int Stride) Shape(KernelOutput written)
            => written switch {
                KernelOutput.Rows rows => (rows.Count, rows.Stride),
                KernelOutput.Updated { Prior: KernelRows rows } => (rows.Count, rows.Stride),
                KernelOutput.Updated or KernelOutput.Picture or KernelOutput.Volume => (0, 0),
            };
    }
}
