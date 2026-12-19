using System.Collections.Generic;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using TinyEXR;

namespace Rasm.Metal.Pipelines;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly union TextureBinding(PixelPass, MPSImage, Fin<PixelTable>, Lut3D, Lut1D);

internal sealed record Parameters(Arr<byte> Bytes, Seq<(int Offset, TextureBinding Source)> Bindings) {
    internal static readonly int s_span = Unsafe.SizeOf<metal_step_header>();

    internal static Parameters NoArguments { get; } = new([], []);

    internal static Parameters Of<T>(T value, Seq<(int Offset, TextureBinding Source)> bindings = default) where T : unmanaged
        => new(toArray(MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in value))), bindings);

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
        Parameters head = Aligned;
        Seq<(Parameters Body, int Stride)> steps = contents.Map(static content => content.Aligned)
            .Map(static body => (Body: body, Stride: s_span + body.Bytes.Length)).Strict();
        Seq<int> starts = steps.Scan(head.Bytes.Length + s_span, static (at, step) => at + step.Stride);
        return new(
            [.. head.Bytes.AsSpan(), .. steps.Bind(static step => Of(new metal_step_header { stride = (uint)step.Stride }).Bytes.ToSeq() + step.Body.Bytes.ToSeq())],
            head.Bindings + steps.Zip(starts, static (step, at) => step.Body.Bindings.Map(binding => (Offset: at + binding.Offset, binding.Source))).Flatten().Strict());
    }

    internal KernelDispatch Called(string function) => new(typeof(KernelDispatch).Assembly, function, Aligned);

    private Parameters Aligned => Bytes.Length % s_span is 0 ? this : this with { Bytes = Bytes.AddRange(new byte[s_span - Bytes.Length % s_span]) };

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

internal sealed record KernelDispatch(Assembly Library, string Function, Parameters Parameters) {
    internal long WorkUnits { get; init => field = long.Max(1, value); } = 1L;
    internal bool SupportsRegions { get; init; } = true;
    internal Option<MTLSize> Tile { get; init; }
    internal Option<nuint> ThreadgroupMemory { get; init; }
    internal (int Width, int Height) Block { get; init; } = (1, 1);
    internal bool Vertical { get; init; }
}
