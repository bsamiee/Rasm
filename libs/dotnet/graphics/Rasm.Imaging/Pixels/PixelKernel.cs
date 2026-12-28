using System.Collections.Generic;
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

public interface IGpuResource {
    public Option<UInt128> Version { get; }
}

public closed class KernelResource {
    private sealed class Absent : KernelResource;

    public static KernelResource Unbound { get; } = new Absent();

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

    public sealed class Deferred(UInt128 key, int count, int stride, IO<IGpuResource> opened) : KernelRows(count, stride) {
        public UInt128 Key { get; } = key;
        public IO<IGpuResource> Opened { get; } = opened;
    }

    public static KernelRows Of<T>(params ReadOnlySpan<T> rows) where T : unmanaged => new Stated(new(MemoryMarshal.AsBytes(rows).ToArray(), []), Unsafe.SizeOf<T>());

    public static KernelRows Of<TRow, T>(Seq<TRow> rows, Func<Func<KernelResource, KernelHandle>, TRow, T> stated) where T : unmanaged
        => new Stated(BoundRecord.Stacked(rows.Map(row => BoundRecord.Of(bind => stated(bind, row)))), Unsafe.SizeOf<T>());

    public Reading<ReadOnlyMemory<T>> Read<T>() where T : unmanaged
        => new(this is Stated ? [] : [this], found => Fault.Unless(Stride == Unsafe.SizeOf<T>(), ImagingReason.Mismatch, (typeof(T), Stride))
            .Bind(_ => this is Stated stated ? stated.Record.Bytes : found(this))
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

    public static BoundRecord Of<T>(Func<Func<KernelResource, KernelHandle>, T> record) where T : unmanaged {
        List<KernelResource> sources = [with(Slots<T>.s_offsets.Count)];
        BoundRecord stated = Of(record(source => {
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

    public static BoundRecord Stacked(Seq<BoundRecord> rows) {
        Seq<BoundRecord> stated = rows.Strict();
        byte[] bytes = new byte[stated.Sum(static row => row.Bytes.Length)];
        return new(bytes, stated.Fold((Offset: 0, Handles: Seq<(int Offset, KernelResource Source)>()), (held, row) => {
            row.Bytes.Span.CopyTo(bytes.AsSpan(held.Offset));
            return (held.Offset + row.Bytes.Length, held.Handles + row.Handles.Map(handle => (Offset: held.Offset + handle.Offset, handle.Source)));
        }).Handles.Strict());
    }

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

public sealed record PixelKernel(Assembly Library, string Entry) {
    private const string Suffix = "_parameters";
    private const string Prefix = "metal_";

    private static readonly ConditionalWeakTable<Type, string> s_names = [];

    public BoundRecord Record { get; init; } = new(default, []);
    public Seq<KernelResource> Reads { get; init; } = [];
    public Seq<(int Index, uint Value)> Constants { get; init; } = [];

    // --- [RECORDS]

    public static PixelKernel Of<T>(T record) where T : unmanaged => new(typeof(T).Assembly, Named(typeof(T))) { Record = BoundRecord.Of(record) };

    public static PixelKernel Of<T>(Func<Func<KernelResource, KernelHandle>, T> record) where T : unmanaged
        => new(typeof(T).Assembly, Named(typeof(T))) { Record = BoundRecord.Of(record) };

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

public sealed record KernelGrid {
    public int Width { get; }
    public int Height { get; }
    public int Depth { get; }
    public bool Grouped { get; }
    public bool Tiled { get; }

    private KernelGrid(int width, int height, int depth, bool grouped, bool tiled = false) => (Width, Height, Depth, Grouped, Tiled) = (width, height, depth, grouped, tiled);

    public static KernelGrid Threads(int width, int height = 1, int depth = 1) => new(width, height, depth, grouped: false);

    public static KernelGrid Groups(int width, int height = 1, int depth = 1) => new(width, height, depth, grouped: true);

    public static KernelGrid Tiles(int width, int height) => new(width, height, 1, grouped: true, tiled: true);
}

public closed record KernelOutput {
    public sealed record Picture(Option<PixelExtent> Extent = default, int Channels = 4) : KernelOutput {
        public Option<Imaging.Picture> Like { get; init; }
    }

    public sealed record Volume(PixelExtent Extent, int Depth, int Channels = 4) : KernelOutput;

    public sealed record Rows(int Count, int Stride) : KernelOutput {
        public static Rows Of<T>(int count) where T : unmanaged => new(count, Unsafe.SizeOf<T>());
    }

    public sealed record Updated(KernelResource Prior) : KernelOutput;
}

public sealed record KernelPlan(
    Assembly Library,
    nint Planner,
    PixelExtent Size,
    Func<(nint Address, IDisposable Owner)> Record) {
    public Option<string> ShaderResource { get; init; }

    public Seq<(uint Role, KernelResource Resource)> Reads { get; init; } = [];

    public Seq<uint> Mipmapped { get; init; } = [];

    public Seq<KernelResource> Reached { get; init; } = [];

    public Seq<uint> Writes { get; init; } = [];

    public Option<UInt128> Version { get; init; }

    public Option<object> Kept { get; init; }
}

public readonly union KernelWork(PixelKernel, KernelPlan);

public sealed class KernelRun(KernelWork work, params Seq<KernelOutput> outputs) {
    public KernelWork Work { get; } = work;
    public Seq<KernelOutput> Outputs { get; } = outputs.Strict();

    public Seq<KernelResource> Reads => Work switch { PixelKernel kernel => kernel.Reads, KernelPlan plan => plan.Reads.Map(static read => read.Resource) + plan.Reached };

    public object Function => Work switch { PixelKernel kernel => (kernel.Library, kernel.Entry), KernelPlan plan => (plan.Library, plan.ShaderResource, plan.Planner) };

    public Option<KernelGrid> Grid { get; init; }
    public int GroupBytes { get; init; }

    public Picture Picture(int output = 0) => new Picture.Kernel(this, output);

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
