using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.IO.Hashing;
using System.Numerics;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Encoding;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class PassGraph(Func<ImageSource, UInt128> content) {
    private readonly Dictionary<PixelPass, UInt128> digests = new();
    private readonly OrderedDictionary<UInt128, Node> lowered = new();

    internal Seq<Node> Nodes => toSeq(lowered.Values);

    internal UInt128 Digest(PixelPass pass) {
        if (digests.TryGetValue(pass, out UInt128 known))
            return known;
        PixelPass resolved = Plan.Resolved(pass);
        UInt128 digest = ReferenceEquals(resolved, pass) ? Lower(pass) : Digest(resolved);
        digests[pass] = digest;
        return digest;
    }

    private UInt128 Lower(PixelPass pass) {
        Work work = Plan.Lowering(pass);
        XxHash128 digest = new();
        Seq<UInt128> edges = new Visit(pass, Digest, content).Appended(digest, work).Distinct().Strict();
        UInt128 key = digest.GetCurrentHashAsUInt128();
        lowered.TryAdd(key, new Node(key, work, edges, Readers: 0, Plan.Constant(work, edges.Map(edge => lowered[edge].Constant))));
        return key;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal sealed record Visit(PixelPass Self, Func<PixelPass, UInt128> Pass, Func<ImageSource, UInt128> Content) {
    private static readonly AtomHashMap<Type, Shape> Shapes = AtomHashMap<Type, Shape>();
    private static readonly ConditionalWeakTable<object, StrongBox<UInt128>> Settled = new();

    internal Seq<UInt128> Appended(XxHash128 digest, object? value) =>
        value is null
            ? Wrote(digest.Integer((byte)0))
            : value.GetType() switch {
                var type => Shapes.FindOrAdd(type, () => Shape.Of(type)) switch { var shape => Typed(digest.Integer(shape.Key), value, shape) },
            };

    private Seq<UInt128> Typed(XxHash128 digest, object value, Shape shape) =>
        value switch {
            PixelPass pass when !ReferenceEquals(pass, Self) => Pass(pass) switch { var edge => Wrote(digest.Integer(edge)).Add(edge) },
            PixelPass => Fields(digest, value, shape),
            ImageSource source => Wrote(digest.Integer(Content(source))),
            Assembly library => Wrote(digest.Text(library.GetName().FullName)),
            string text => Wrote(digest.Text(text)),
            bool flag => Wrote(digest.Integer(flag ? (byte)1 : (byte)0)),
            byte number => Wrote(digest.Integer(number)),
            sbyte number => Wrote(digest.Integer(number)),
            short number => Wrote(digest.Integer(number)),
            ushort number => Wrote(digest.Integer(number)),
            char number => Wrote(digest.Integer((ushort)number)),
            int number => Wrote(digest.Integer(number)),
            uint number => Wrote(digest.Integer(number)),
            long number => Wrote(digest.Integer(number)),
            ulong number => Wrote(digest.Integer(number)),
            nint number => Wrote(digest.Integer(number)),
            nuint number => Wrote(digest.Integer(number)),
            Half number => Wrote(digest.Integer(BitConverter.HalfToUInt16Bits(number))),
            float number => Wrote(digest.Integer(BitConverter.SingleToUInt32Bits(number))),
            double number => Wrote(digest.Integer(BitConverter.DoubleToUInt64Bits(number))),
            Enum code => Wrote(digest.Integer(Convert.ToInt64(code, CultureInfo.InvariantCulture))),
            byte[] bytes => Wrote(digest.Bytes(bytes)),
            int[] numbers => Wrote(digest.Bytes(MemoryMarshal.AsBytes(numbers.AsSpan()))),
            float[] numbers => Wrote(digest.Bytes(MemoryMarshal.AsBytes(numbers.AsSpan()))),
            double[] numbers => Wrote(digest.Bytes(MemoryMarshal.AsBytes(numbers.AsSpan()))),
            Vector4[] numbers => Wrote(digest.Bytes(MemoryMarshal.AsBytes(numbers.AsSpan()))),
            ReadOnlyMemory<byte> bytes => Wrote(digest.Bytes(bytes.Span)),
            ReadOnlyMemory2D<float> grid => Wrote(toSeq(Range(0, grid.Height)).Fold(digest.Integer(grid.Height).Integer(grid.Width), (written, row) => written.Bytes(MemoryMarshal.AsBytes(grid.Span.GetRowSpan(row))))),
            Delegate => throw new NotSupportedException(shape.Type.FullName),
            _ when shape.Singletons.TryGetValue(value, out string? named) => Wrote(digest.Text(named)),
            IConvertible<string> text => Wrote(digest.Text(text.ToValue())),
            IEnumerable items when shape.Unordered => Ordered(digest, toSeq(items.Cast<object?>()).Map(Child).Strict()),
            IEnumerable items when shape.Enumerated => toSeq(items.Cast<object?>()).Strict() switch { var listed => listed.Fold(Wrote(digest.Integer(listed.Count)), (edges, item) => edges + Appended(digest, item)) },
            _ when shape.Type.IsValueType => Fields(digest, value, shape),
            _ when Settled.TryGetValue(value, out StrongBox<UInt128>? settled) => Wrote(digest.Integer(settled.Value)),
            _ => Settles(digest, value, shape),
        };

    private Seq<UInt128> Settles(XxHash128 digest, object value, Shape shape) {
        (UInt128 own, Seq<UInt128> edges) = Child(value, shape);
        if (edges.IsEmpty)
            _ = Settled.TryAdd(value, new StrongBox<UInt128>(own));
        return Wrote(digest.Integer(own)) + edges;
    }

    private Seq<UInt128> Fields(XxHash128 digest, object value, Shape shape) => shape.Fields.Fold(Seq<UInt128>(), (edges, field) => edges + Appended(digest, field.GetValue(value)));

    private (UInt128 Digest, Seq<UInt128> Edges) Child(object value, Shape shape) =>
        new XxHash128() switch { var own => Fields(own, value, shape) switch { var edges => (own.GetCurrentHashAsUInt128(), edges) } };

    private (UInt128 Digest, Seq<UInt128> Edges) Child(object? value) =>
        new XxHash128() switch { var own => Appended(own, value) switch { var edges => (own.GetCurrentHashAsUInt128(), edges) } };

    private static Seq<UInt128> Ordered(XxHash128 digest, Seq<(UInt128 Digest, Seq<UInt128> Edges)> entries) =>
        toSeq(entries.OrderBy(static entry => entry.Digest)).Fold(Wrote(digest.Integer(entries.Count)), (edges, entry) => Wrote(digest.Integer(entry.Digest)) + edges + entry.Edges);

    private static Seq<UInt128> Wrote(XxHash128 _) => [];

    private sealed record Shape(Type Type, UInt128 Key, Seq<FieldInfo> Fields, FrozenDictionary<object, string> Singletons, bool Unordered, bool Enumerated) {
        internal static Shape Of(Type type) =>
            new(type,
                new XxHash128().Text(type.AssemblyQualifiedName ?? type.Name).GetCurrentHashAsUInt128(),
                Hierarchy(type).Bind(static level => toSeq(level.GetFields(BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.DeclaredOnly).OrderBy(static field => field.Name, StringComparer.Ordinal))).Strict(),
                type.IsValueType
                    ? FrozenDictionary<object, string>.Empty
                    : Hierarchy(type)
                        .Bind(static level => toSeq(level.GetFields(BindingFlags.Static | BindingFlags.Public | BindingFlags.DeclaredOnly)))
                        .Filter(field => field.IsInitOnly && field.FieldType.IsAssignableFrom(type))
                        .Map(static field => Optional(field.GetValue(null)).Map(item => (Item: item, field.Name)))
                        .Somes()
                        .DistinctBy(static entry => entry.Item, ReferenceEqualityComparer.Instance)
                        .ToFrozenDictionary(static entry => entry.Item, static entry => entry.Name, ReferenceEqualityComparer.Instance),
                type.IsGenericType && (type.GetGenericTypeDefinition() == typeof(HashMap<,>) || type.GetGenericTypeDefinition() == typeof(LanguageExt.HashSet<>)),
                typeof(IEnumerable).IsAssignableFrom(type) && !(type.IsGenericType && type.GetGenericTypeDefinition() == typeof(ImmutableArray<>)));

        private static Seq<Type> Hierarchy(Type type) => Optional(type.BaseType).Map(Hierarchy).IfNone(Seq<Type>()).Add(type);
    }
}
