using System.Collections;
using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using System.IO.Hashing;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Storage.Digests;

namespace Rasm.Metal.Pictures;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record PictureDigest(
    object Self, Func<(XxHash128 Digest, Seq<UInt128> Edges), KernelResource, Fin<(XxHash128 Digest, Seq<UInt128> Edges)>> Resource, Func<PixelSource, Fin<UInt128>> Content) {
    private sealed class Shape(Type type) {
        internal UInt128 Key { get; } = new XxHash128().Text(type.AssemblyQualifiedName ?? type.Name).GetCurrentHashAsUInt128();
        internal Seq<FieldInfo> Fields { get; } = Hierarchy(type).Bind(static level =>
            toSeq(level.GetFields(BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.DeclaredOnly).OrderBy(static field =>
                field.Name, StringComparer.Ordinal))).Strict();
        internal bool Unordered { get; } = type.IsGenericType && (type.GetGenericTypeDefinition() == typeof(HashMap<,>)
            || type.GetGenericTypeDefinition() == typeof(LanguageExt.HashSet<>));
        internal bool Enumerated { get; } = type.IsAssignableTo(typeof(IEnumerable)) && !(type.IsGenericType && type.GetGenericTypeDefinition() == typeof(ImmutableArray<>));
        internal bool Referenceless { get; } = Unreferenced(type);
        internal Option<Func<object, byte[]>> Packed { get; } = type.IsValueType && Unreferenced(type)
            ? Some(((Func<object, byte[]>)Raw<int>).Method.GetGenericMethodDefinition().MakeGenericMethod(type).CreateDelegate<Func<object, byte[]>>()) : None;
        internal bool Plain { get; } = Element(type) is { } element && Unreferenced(element);

        private static byte[] Raw<T>(object value) where T : unmanaged => MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in Unsafe.Unbox<T>(value))).ToArray();

        private static bool Unreferenced(Type type)
            => type.IsPrimitive || type.IsEnum || type.IsPointer
                || (type.IsValueType && type.GetFields(BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic).All(static field => Unreferenced(field.FieldType)));

        private static Type? Element(Type type)
            => type.IsArray
                ? type.GetElementType()
                : type.GetInterfaces().Prepend(type).FirstOrDefault(static face => face.IsGenericType
                    && face.GetGenericTypeDefinition() == typeof(IEnumerable<>))?.GetGenericArguments()[0];

        private static Seq<Type> Hierarchy(Type type) => Optional(type.BaseType).Map(Hierarchy).IfNone(Seq<Type>()).Add(type);
    }

    private static readonly Func<Type, Shape> s_shapes = memoUnsafe<Type, Shape>(static type => new Shape(type));
    private static readonly ConditionalWeakTable<object, StrongBox<UInt128>> s_settled = [];

    internal static readonly Func<Assembly, UInt128> s_library = memoUnsafe<Assembly, UInt128>(static library => new XxHash128()
        .Text(library.GetName().FullName).Id(library.ManifestModule.ModuleVersionId).GetCurrentHashAsUInt128());

    internal static Seq<KernelResource> Inputs(Picture self) => Within(self, self, s_shapes(self.GetType()));

    private static Seq<KernelResource> Read(Picture self, object? value)
        => value switch {
            null => [],
            KernelResource resource when !ReferenceEquals(resource, self) => [resource],
            PixelSource or Assembly or string or Delegate or Enum or ReadOnlyMemory<byte> or ReadOnlyMemory2D<float> or IConvertible<string> or IConvertible<int> => [],
            _ when s_settled.TryGetValue(value, out _) => [],
            _ => s_shapes(value.GetType()) switch { { Referenceless: true } or { Plain: true } => [], { Unordered: true } or { Enumerated: true } =>
                toSeq(((IEnumerable)value).Cast<object?>()).Bind(item => Read(self, item)),
                var shape => Within(self, value, shape),
            },
        };

    private static Seq<KernelResource> Within(Picture self, object value, Shape shape) => shape.Fields.Bind(field => Read(self, field.GetValue(value)));

    internal Fin<(XxHash128 Digest, Seq<UInt128> Edges)> Appended((XxHash128 Digest, Seq<UInt128> Edges) held, object? value)
        => value is null
            ? (held.Digest.Integer((byte)0), held.Edges)
            : Typed(held, value, s_shapes(value.GetType()));

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> Typed((XxHash128 Digest, Seq<UInt128> Edges) held, object value, Shape shape) {
        (XxHash128 digest, Seq<UInt128> edges) = (held.Digest.Integer(shape.Key), held.Edges);
        return value switch {
            KernelResource resource when !ReferenceEquals(resource, Self) => Resource((digest, edges), resource),
            KernelResource => Fields((digest, edges), value, shape),
            PixelSource source => Content(source).Map(identified => (digest.Integer(identified), edges)),
            Assembly library => (digest.Integer(s_library(library)), edges),
            string text => (digest.Text(text), edges),
            nint number => (digest.Integer((long)number), edges),
            nuint number => (digest.Integer((ulong)number), edges),
            ulong or Enum when Type.GetTypeCode(value.GetType()) is TypeCode.UInt64 => (digest.Integer(Convert.ToUInt64(value, CultureInfo.InvariantCulture)), edges),
            bool or byte or sbyte or short or ushort or char or int or uint or long or Enum => (digest.Integer(Convert.ToInt64(value, CultureInfo.InvariantCulture)), edges),
            Half number => (digest.Integer(BitConverter.HalfToUInt16Bits(number)), edges),
            float number => (digest.Integer(BitConverter.SingleToUInt32Bits(number)), edges),
            double number => (digest.Integer(BitConverter.DoubleToUInt64Bits(number)), edges),
            System.Array rows when shape.Plain => (digest.Bytes(Stored(rows)), edges),
            ReadOnlyMemory<byte> bytes => (digest.Bytes(bytes.Span), edges),
            ReadOnlyMemory2D<float> grid => (Range(0, grid.Height).Fold(digest.Integer(grid.Height).Integer(grid.Width), (written, row) =>
                written.Bytes(MemoryMarshal.AsBytes(grid.Span.GetRowSpan(row)))), edges),
            Delegate => Fault.Of(ImagingReason.Unsupported, value.GetType()),
            IConvertible<string> text => (digest.Text(text.ToValue()), edges),
            IConvertible<int> number => (digest.Integer(number.ToValue()), edges),
            IEnumerable items when shape.Unordered => Ordered((digest, edges), items),
            IEnumerable items when shape.Enumerated => Listed((digest, edges), toSeq(items.Cast<object?>()).Strict()),
            ValueType => shape.Packed.Match(Some: packed => Fin.Succ((digest.Bytes(packed(value)), edges)), None: () => Fields((digest, edges), value, shape)),
            _ when s_settled.TryGetValue(value, out StrongBox<UInt128>? settled) => (digest.Integer(settled.Value), edges),
            _ => Fields((new XxHash128(), []), value, shape).Map(hashed => hashed switch {
                (var own, []) => (digest.Integer(s_settled.GetOrAdd(value, static (_, hash) => new StrongBox<UInt128>(hash.GetCurrentHashAsUInt128()), own).Value), edges),
                var (own, read) => (digest.Integer(own.GetCurrentHashAsUInt128()), edges + read),
            }),
        };
    }

    [Description("Rows of any plain type as they lie in memory, so that a mesh is hashed as fast as it is read")]
    private static ReadOnlySpan<byte> Stored(System.Array rows)
        => rows.GetType().GetElementType() is { } row
            ? MemoryMarshal.CreateReadOnlySpan(ref MemoryMarshal.GetArrayDataReference(rows), checked(rows.Length * RuntimeHelpers.SizeOf(row.TypeHandle))) : [];

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> Listed((XxHash128 Digest, Seq<UInt128> Edges) held, Seq<object?> items)
        => items.FoldM((held.Digest.Integer(items.Count), held.Edges), Appended).As();

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> Fields((XxHash128 Digest, Seq<UInt128> Edges) held, object value, Shape shape)
        => shape.Fields.FoldM(held, (written, field) => Appended(written, field.GetValue(value))).As();

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> Ordered((XxHash128 Digest, Seq<UInt128> Edges) held, IEnumerable items)
        => toSeq(items.Cast<object?>()).TraverseM(item => Appended((new XxHash128(), []), item)
                .Map(static read => (Digest: read.Digest.GetCurrentHashAsUInt128(), read.Edges))).As()
            .Map(entries => entries.OrderBy(static entry => entry.Digest)
                .Aggregate((Digest: held.Digest.Integer(entries.Count), held.Edges), static (written, entry) => (written.Digest.Integer(entry.Digest),
                    written.Edges + entry.Edges)));
}
