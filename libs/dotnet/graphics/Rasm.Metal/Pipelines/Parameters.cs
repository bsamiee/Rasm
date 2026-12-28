using System.Collections.Generic;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using TinyEXR;

namespace Rasm.Metal.Pipelines;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly union TextureBinding(Picture, MPSImage, Fin<PixelTable>, Lut3D, Lut1D);

internal sealed record Parameters(ReadOnlyMemory<byte> Bytes, Seq<(int Offset, TextureBinding Source)> Bindings) {
    private static class Slots<T> where T : unmanaged {
        internal static readonly Seq<int> s_offsets = Within(typeof(T)).Map(static slot => slot.Shift + (slot.Path.IsEmpty ? 0 : Offset([.. slot.Path]))).Strict();

        private static int Offset(FieldInfo[] path) {
            object boxed = default(T);
            TypedReference slot = TypedReference.MakeTypedReference(boxed, path);
            return (int)Unsafe.ByteOffset(ref Unsafe.As<T, byte>(ref Unsafe.Unbox<T>(boxed)), ref Unsafe.As<metal_table_texture, byte>(ref __refvalue(slot, metal_table_texture)));
        }
    }

    internal static Parameters NoArguments { get; } = new(default, []);

    internal static int HeaderSize => Unsafe.SizeOf<metal_step_header>();
    internal int AlignedLength => Aligned(Bytes.Length);

    private static int Aligned(int size) => checked((size + HeaderSize - 1) / HeaderSize * HeaderSize);

    internal static Parameters Of<T>(T value, Seq<(int Offset, TextureBinding Source)> bindings = default, ReadOnlySpan<byte> payload = default) where T : unmanaged {
        int offset = payload.IsEmpty ? Unsafe.SizeOf<T>() : Aligned(Unsafe.SizeOf<T>());
        byte[] bytes = new byte[checked(offset + payload.Length)];
        MemoryMarshal.Write(bytes, in value);
        payload.CopyTo(bytes.AsSpan(offset));
        return new(bytes, bindings);
    }

    internal static Parameters Of<T>(Func<Func<TextureBinding, metal_table_texture>, T> written) where T : unmanaged => Bound(written, static (value, bindings) => Of(value, bindings));

    internal static TResult Bound<T, TSource, TResult>(
        Func<Func<TSource, metal_table_texture>, T> written, Func<T, Seq<(int Offset, TSource Source)>, TResult> build) where T : unmanaged {
        List<TSource> tables = [with(Slots<T>.s_offsets.Count)];
        T value = written(table => {
            tables.Add(table);
            return new metal_table_texture { handle = (ulong)tables.Count };
        });
        return build(value, (from offset in Slots<T>.s_offsets
                             let slot = MemoryMarshal.Read<metal_table_texture>(MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in value))[offset..])
                             where slot.handle is not 0
                             select (Offset: offset, Source: tables[(int)slot.handle - 1])).Strict());
    }

    internal Parameters Followed(Parameters block) {
        int offset = AlignedLength;
        byte[] bytes = Extended(block.Bytes.Length);
        block.Bytes.Span.CopyTo(bytes.AsSpan(offset));
        return new(bytes, (Bindings + block.Bindings.Map(binding => (Offset: offset + binding.Offset, binding.Source))).Strict());
    }

    internal Parameters Record(params Seq<Parameters> contents) {
        Seq<Parameters> steps = contents.Strict();
        byte[] bytes = Extended(steps.Sum(static step => HeaderSize + step.AlignedLength));
        return new(bytes, steps.Fold((Offset: AlignedLength, Bindings), (held, step) => {
            int stride = HeaderSize + step.AlignedLength;
            int body = held.Offset + HeaderSize;
            step.Bytes.Span.CopyTo(Step(bytes.AsSpan(held.Offset), stride));
            return (held.Offset + stride, held.Bindings + step.Bindings.Map(binding => (Offset: body + binding.Offset, binding.Source)));
        }).Bindings.Strict());
    }

    internal Parameters Record<T>(Seq<T> contents) where T : unmanaged {
        Seq<T> steps = contents.Strict();
        int stride = HeaderSize + Aligned(Unsafe.SizeOf<T>());
        byte[] bytes = Extended(checked(steps.Count * stride));
        ignore(steps.Fold(AlignedLength, (offset, step) => {
            MemoryMarshal.Write(Step(bytes.AsSpan(offset), stride), in step);
            return offset + stride;
        }));
        return new(bytes, Bindings);
    }

    private byte[] Extended(int size) {
        byte[] bytes = new byte[checked(AlignedLength + size)];
        Bytes.Span.CopyTo(bytes);
        return bytes;
    }

    private static Span<byte> Step(Span<byte> buffer, int stride) {
        MemoryMarshal.Write(buffer, new metal_step_header { stride = (uint)stride });
        return buffer[HeaderSize..stride];
    }

    private static Seq<(Seq<FieldInfo> Path, int Shift)> Within(Type type)
        => type switch {
            _ when type == typeof(metal_table_texture) => [([], 0)], { IsPrimitive: true } or { IsEnum: true } => [],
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
