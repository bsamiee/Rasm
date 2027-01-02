using System.Collections;
using System.Collections.Generic;
using System.IO.Hashing;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Storage.Digests;
using Wacton.Unicolour;

namespace Rasm.Metal.Pictures;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly union GraphInput(UInt128, IGpuResource, PixelSource);

internal sealed record PictureDigest(
    object Self, Func<(XxHash128 Digest, Seq<GraphInput> Edges), KernelResource, Fin<(XxHash128 Digest, Seq<GraphInput> Edges)>> Resource, Func<PixelSource, Fin<UInt128>> Content) {
    private sealed class Shape(Type type) {
        private static readonly Func<Type, bool> s_plain = memoUnsafe<Type, bool>(static type =>
            type.IsPointer || (type.IsValueType && !Specialized(RuntimeHelpers.IsReferenceOrContainsReferences<int>, type)()));

        internal UInt128 Key { get; } = new XxHash128().Text(type.AssemblyQualifiedName ?? type.Name).GetCurrentHashAsUInt128();

        internal Seq<FieldInfo> Fields { get; } = Hierarchy(type).Bind(static level =>
            toSeq(level.GetFields(BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.DeclaredOnly).OrderBy(static field =>
                field.Name, StringComparer.Ordinal))).Strict();

        internal bool Unordered { get; } = type.IsGenericType && (type.GetGenericTypeDefinition() == typeof(HashMap<,>)
            || type.GetGenericTypeDefinition() == typeof(LanguageExt.HashSet<>));

        internal bool Enumerated { get; } = type.IsAssignableTo(typeof(IEnumerable)) && !(type.IsGenericType && type.GetGenericTypeDefinition() == typeof(ImmutableArray<>));
        internal Option<Func<XxHash128, object, XxHash128>> Packed { get; } = type.IsSZArray
            ? Optional(type.GetElementType()).Filter(static element => element.IsValueType && Nullable.GetUnderlyingType(element) is null && s_plain(element))
                .Map(static element => Specialized(Rows<int>, element))
            : type.IsValueType && s_plain(type) ? Some(Specialized(Raw<int>, type)) : None;

        internal bool Plain { get; } = s_plain(type) || (Element(type) is { } element && s_plain(element));

        private static T Specialized<T>(T operation, Type type) where T : Delegate => operation.Method.GetGenericMethodDefinition().MakeGenericMethod(type).CreateDelegate<T>();

        private static XxHash128 Raw<T>(XxHash128 digest, object value) where T : unmanaged => digest.Bytes(MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in Unsafe.Unbox<T>(value))));

        private static XxHash128 Rows<T>(XxHash128 digest, object value) where T : unmanaged => digest.Bytes(MemoryMarshal.AsBytes((T[])value));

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
            Field field => Field.Resources(Field.Ordered(field)),
            PixelSource or Type or Assembly or string or Unicolour or Delegate or Enum or ReadOnlyMemory<byte> or ReadOnlyMemory2D<float> or IConvertible<string> or IConvertible<int> => [],
            _ when s_settled.TryGetValue(value, out _) => [],
            _ => s_shapes(value.GetType()) switch { { Plain: true } => [], { Unordered: true } or { Enumerated: true } =>
                toSeq(((IEnumerable)value).Cast<object?>()).Bind(item => Read(self, item)),
                var shape => Within(self, value, shape),
            },
        };

    private static Seq<KernelResource> Within(Picture self, object value, Shape shape) => shape.Fields.Bind(field => Read(self, field.GetValue(value)));

    internal Fin<(XxHash128 Digest, Seq<GraphInput> Edges)> Appended((XxHash128 Digest, Seq<GraphInput> Edges) held, object? value)
        => value is null
            ? (held.Digest.Integer((byte)0), held.Edges)
            : Typed(held, value, s_shapes(value.GetType()));

    private Fin<(XxHash128 Digest, Seq<GraphInput> Edges)> Typed((XxHash128 Digest, Seq<GraphInput> Edges) held, object value, Shape shape) {
        (XxHash128 digest, Seq<GraphInput> edges) = (held.Digest.Integer(shape.Key), held.Edges);
        return value switch {
            KernelResource resource when !ReferenceEquals(resource, Self) => Resource((digest, edges), resource),
            KernelResource => Fields((digest, edges), value, shape),
            PixelSource source => Content(source).Map(identified => (digest.Integer(identified), edges.Add(source))),
            Field field => Appended((digest, edges), (field.Record, field.Bytes, field.Parts, field.Lane, field.Response)),
            Type type => (digest.Integer(s_shapes(type).Key), edges),
            Assembly library => (digest.Integer(s_library(library)), edges),
            string text => (digest.Text(text), edges),
            Unicolour color => (Written(color), edges),
            ReadOnlyMemory<byte> bytes => (digest.Bytes(bytes.Span), edges),
            ReadOnlyMemory2D<float> grid => (Range(0, grid.Height).Fold(digest.Integer(grid.Height).Integer(grid.Width), (written, row) =>
                written.Bytes(MemoryMarshal.AsBytes(grid.Span.GetRowSpan(row)))), edges),
            Delegate => Fault.Of(ImagingReason.Unsupported, value.GetType()),
            IConvertible<string> text => (digest.Text(text.ToValue()), edges),
            IConvertible<int> number => (digest.Integer(number.ToValue()), edges),
            _ when shape.Packed.IsSome => (shape.Packed.Fold(digest, (written, packed) => packed(written, value)), edges),
            IEnumerable items when shape.Unordered => Ordered((digest, edges), items),
            IEnumerable items when shape.Enumerated => Listed((digest, edges), toSeq(items.Cast<object?>()).Strict()),
            ValueType => Fields((digest, edges), value, shape),
            _ when s_settled.TryGetValue(value, out StrongBox<UInt128>? settled) => (digest.Integer(settled.Value), edges),
            _ => Fields((new XxHash128(), []), value, shape).Map(hashed => hashed switch {
                (var own, []) => (digest.Integer(s_settled.GetOrAdd(value, static (_, hash) => new StrongBox<UInt128>(hash.GetCurrentHashAsUInt128()), own).Value), edges),
                var (own, read) => (digest.Integer(own.GetCurrentHashAsUInt128()), edges + read),
            }),
        };

        XxHash128 Written(Unicolour color) {
            (double red, double green, double blue) = color.ConvertToConfiguration(Gamut.StandardRgb.Configuration).RgbLinear.Tuple;
            return digest.Number(red).Number(green).Number(blue).Number(color.Alpha.A);
        }
    }

    private Fin<(XxHash128 Digest, Seq<GraphInput> Edges)> Listed((XxHash128 Digest, Seq<GraphInput> Edges) held, Seq<object?> items)
        => items.FoldM((held.Digest.Integer(items.Count), held.Edges), Appended).As();

    private Fin<(XxHash128 Digest, Seq<GraphInput> Edges)> Fields((XxHash128 Digest, Seq<GraphInput> Edges) held, object value, Shape shape)
        => shape.Fields.FoldM(held, (written, field) => Appended(written, field.GetValue(value))).As();

    private Fin<(XxHash128 Digest, Seq<GraphInput> Edges)> Ordered((XxHash128 Digest, Seq<GraphInput> Edges) held, IEnumerable items)
        => toSeq(items.Cast<object?>()).TraverseM(item => Appended((new XxHash128(), []), item)
                .Map(static read => (Digest: read.Digest.GetCurrentHashAsUInt128(), read.Edges))).As()
            .Map(entries => entries.OrderBy(static entry => entry.Digest)
                .Aggregate((Digest: held.Digest.Integer(entries.Count), held.Edges), static (written, entry) => (written.Digest.Integer(entry.Digest),
                    written.Edges + entry.Edges)));
}
