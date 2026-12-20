using System.Collections.Generic;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using MetalPerformanceShaders;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using TinyEXR;

namespace Rasm.Metal.Pipelines;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly union TextureBinding(PixelPass, MPSImage, Fin<PixelTable>, Lut3D, Lut1D);

internal sealed record Parameters(ReadOnlyMemory<byte> Bytes, Seq<(int Offset, TextureBinding Source)> Bindings) {
    internal static int HeaderSize => Unsafe.SizeOf<metal_step_header>();
    internal int AlignedLength => Aligned(Bytes.Length);

    internal static Parameters NoArguments { get; } = new(default, []);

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

    internal Parameters Record(params Seq<Parameters> contents) {
        Seq<Parameters> steps = contents.Strict();
        byte[] bytes = new byte[checked(AlignedLength + steps.Sum(static step => HeaderSize + step.AlignedLength))];
        Bytes.Span.CopyTo(bytes);
        return new(bytes, steps.Fold((Offset: AlignedLength, Bindings), (held, step) => {
            int stride = HeaderSize + step.AlignedLength;
            int body = held.Offset + HeaderSize;
            MemoryMarshal.Write(bytes.AsSpan(held.Offset), new metal_step_header { stride = (uint)stride });
            step.Bytes.Span.CopyTo(bytes.AsSpan(body));
            return (held.Offset + stride, held.Bindings + step.Bindings.Map(binding => (body + binding.Offset, binding.Source)));
        }).Bindings.Strict());
    }

    private static class Slots<T> where T : unmanaged {
        internal static readonly Seq<int> s_offsets = Within(typeof(T)).Map(static slot => slot.Shift + (slot.Path.IsEmpty ? 0 : Offset([.. slot.Path]))).Strict();

        private static int Offset(FieldInfo[] path) {
            object boxed = default(T);
            TypedReference slot = TypedReference.MakeTypedReference(boxed, path);
            return (int)Unsafe.ByteOffset(ref Unsafe.As<T, byte>(ref Unsafe.Unbox<T>(boxed)), ref Unsafe.As<metal_table_texture, byte>(ref __refvalue(slot, metal_table_texture)));
        }
    }

    private static Seq<(Seq<FieldInfo> Path, int Shift)> Within(Type type)
        => type switch {
            _ when type == typeof(metal_table_texture) => [([], 0)], { IsPrimitive: true } or { IsEnum: true } => [],
            _ when type.GetCustomAttribute<InlineArrayAttribute>() is { Length: var length }
                && type.GetFields(BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic) is [var element] =>
                toSeq(Range(0, length)).Bind(index => Within(element.FieldType).Map(slot => (element.Cons(slot.Path),
                    slot.Shift + index * RuntimeHelpers.SizeOf(element.FieldType.TypeHandle)))),
            _ => toSeq(type.GetFields(BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic)).Bind(static field => Within(field.FieldType)
                .Map(slot => (field.Cons(slot.Path), slot.Shift))),
        };
}
