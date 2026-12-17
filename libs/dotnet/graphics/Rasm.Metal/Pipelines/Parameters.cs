using System.Buffers.Binary;
using System.Collections.Generic;
using System.Numerics;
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

internal readonly union TextureBinding(PixelPass, MPSImage, TextureBinding.Texels, Lut3D, Lut1D) {
    public sealed record Texels(ImmutableArray<Vector4> Values, int Width);
}

internal sealed record Binding(int Offset, TextureBinding Source);

internal sealed record Parameters(ImmutableArray<byte> Bytes, Seq<Binding> Bindings) {
    internal static readonly int s_span = Unsafe.SizeOf<metal_step_header>();

    internal static Parameters NoArguments { get; } = new([], []);

    internal static Parameters Of<T>(T value) where T : unmanaged => new([.. MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in value))], []);

    internal static Parameters Of<T>(Func<Func<TextureBinding, metal_table_texture>, T> written) where T : unmanaged {
        List<TextureBinding> tables = [with(Slots<T>.s_offsets.Count)];
        T value = written(table => {
            tables.Add(table);
            return new metal_table_texture { handle = (ulong)tables.Count };
        });
        ImmutableArray<byte> bytes = [.. MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in value))];
        return new Parameters(bytes, Slots<T>.s_offsets
            .Map(offset => (Offset: offset, Handle: BinaryPrimitives.ReadUInt64LittleEndian(bytes.AsSpan(offset..))))
            .Filter(static slot => slot.Handle is not 0)
            .Map(slot => new Binding(slot.Offset, tables[(int)slot.Handle - 1])));
    }

    internal Parameters Record(Parameters content) => Record(Seq(content));

    internal Parameters Record(Seq<Parameters> contents) {
        Seq<Parameters> bodies = contents.Map(static content => content.Aligned(s_span)).Strict();
        Parameters head = Aligned(s_span);
        Seq<int> starts = bodies.Scan(head.Bytes.Length, static (at, body) => at + s_span + body.Bytes.Length).Strict();
        Seq<(Parameters Body, int At)> placed = bodies.Map((body, index) => (body, starts[index])).Strict();
        byte[] bytes = new byte[starts[bodies.Count]];
        head.Bytes.CopyTo(bytes);
        placed.Iter(step => {
            metal_step_header header = new() { stride = (uint)(s_span + step.Body.Bytes.Length) };
            MemoryMarshal.AsBytes(new ReadOnlySpan<metal_step_header>(in header)).CopyTo(bytes.AsSpan(step.At));
            step.Body.Bytes.CopyTo(bytes, step.At + s_span);
        });
        return new Parameters(
            ImmutableCollectionsMarshal.AsImmutableArray(bytes),
            head.Bindings + placed.Bind(static step => step.Body.Bindings.Map(binding => binding with { Offset = binding.Offset + step.At + s_span })).Strict());
    }

    internal KernelDispatch Called(string function) => new(typeof(KernelDispatch).Assembly, function, Aligned(s_span));

    private Parameters Aligned(int alignment) => Bytes.Length % alignment is 0 ? this : this with { Bytes = Bytes.AddRange(new byte[alignment - Bytes.Length % alignment]) };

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
    internal long WorkUnits { get; init; } = 1L;
    internal Option<MTLSize> Tile { get; init; }
    internal Option<nuint> ThreadgroupMemory { get; init; }
    internal (int Width, int Height) Block { get; init; } = (1, 1);
    internal bool Vertical { get; init; }
}
