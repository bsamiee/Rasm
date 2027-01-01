using System.Buffers;
using System.Globalization;
using System.Numerics;
using System.Numerics.Tensors;
using System.Text;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using TinyEXR;

namespace Rasm.Imaging.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class LutText {
    private readonly unsafe struct Number(char* text) : IKernel<System.Range, float> {
        public float Invoke(System.Range source)
            => float.TryParse(new ReadOnlySpan<char>(text + source.Start.Value, source.End.Value - source.Start.Value),
                    NumberStyles.Float, CultureInfo.InvariantCulture, out float value)
                ? value
                : float.NaN;
    }

    internal sealed record Scan(ReadOnlyMemory<char> Text, System.Range[] Rows, HashMap<string, System.Range> Keywords) {
        public static Fin<Scan> Of(ReadOnlyMemory<char> text, Seq<string> keywords, bool commented = false) {
            System.Range[] split = new System.Range[text.Span.CountAny(s_breaks) + 1];
            ArraySegment<System.Range> lines = new(split, 0, text.Span.SplitAny(split, "\r\n", StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries));
            return toSeq(commented
                    ? lines.Where(line => text.Span[line][0] is '#').Select(line => new System.Range(line.End.Value - text.Span[line].TrimStart("# \t").Length, line.End))
                        .Where(line => keywords.Exists(known => Word(text.Span[line]).Equals(known, StringComparison.OrdinalIgnoreCase)))
                    : lines.Where(line => !Numeric(text.Span[line]) && text.Span[line][0] is not '#'))
                .FoldM(HashMap<string, System.Range>(), (held, line) => {
                    string word = Word(text.Span[line]).ToString();
                    return (keywords.IsEmpty ? Some(word) : keywords.Find(known => string.Equals(known, word, StringComparison.OrdinalIgnoreCase)))
                        .Filter(key => !held.ContainsKey(key))
                        .ToFin(Fault.Of(ImagingReason.Malformed, word, LineOf(text, line)))
                        .Map(key => held.Add(key, line));
                }).As()
                .Map(stated => new Scan(text, [.. lines.Where(line => Numeric(text.Span[line]))], stated));
        }

        public float[] Row(int row) => Numbers(Text.Span[Rows.ElementAtOrDefault(row)]).IfNone([]);

        public Option<int> Line(int row) => row < Rows.Length ? Some(LineOf(Text, Rows[row])) : None;

        public Fin<T> Required<T>(string keyword, Func<string, Option<T>> parse) => Stated(keyword, parse).Bind(held => held.ToFin(Fault.Of(ImagingReason.Missing, keyword)));

        public Fin<Option<T>> Stated<T>(string keyword, Func<string, Option<T>> parse)
            => Keywords.Find(keyword).Traverse(line => {
                ReadOnlySpan<char> stated = Text.Span[line];
                return parse(stated[Word(stated).Length..].TrimStart().ToString()).ToFin(Fault.Of(ImagingReason.Malformed, keyword, LineOf(Text, line)));
            }).As();

        public Fin<float[]> Table(int first, int width, Int128 count)
            => Fault.Unless(count <= System.Array.MaxLength / width && Rows.Length - first == count, ImagingReason.Miscounted, (count, Rows.Length - first))
                .Bind(Fin<float[]> (_) => {
                    float[] values = GC.AllocateUninitializedArray<float>(width * (Rows.Length - first));
                    Parallel.For(first, Rows.Length, row => {
                        Span<System.Range> tokens = stackalloc System.Range[width];
                        ReadOnlySpan<char> line = Text.Span[Rows[row]];
                        tokens[line.SplitAny(tokens, ReadOnlySpan<char>.Empty, StringSplitOptions.RemoveEmptyEntries)..].Clear();
                        Parsed(line, tokens, values.AsSpan((row - first) * width, width));
                    });
                    return TensorPrimitives.IsFiniteAll(values) ? values : Fault.Of(ImagingReason.Malformed, width,
                        Line(first + System.Array.FindIndex(values, static value => !float.IsFinite(value)) / width));
                });

        private static bool Numeric(ReadOnlySpan<char> line) => line[0] is (>= '0' and <= '9') or '.' or '-' or '+' && Word(line)[^1] is (>= '0' and <= '9') or '.';

        private static ReadOnlySpan<char> Word(ReadOnlySpan<char> line) => line[..(line.IndexOfAny(' ', '\t') is var end and >= 0 ? end : line.Length)];

        private static int LineOf(ReadOnlyMemory<char> text, System.Range line) => 1 + text.Span[..line.Start].CountAny(s_breaks) - text.Span[..line.Start].Count("\r\n");
    }

    internal sealed record Section(string Head, int Count, int Width, Func<int, float> Value) {
        private const int ValuesPerBlock = 3 << 10;

        internal Section(string head) : this(head, 0, 1, static _ => 0f) { }

        public static Section Of(string head, Lut1D curve) => new(head, curve.Data.Length, 3, at => curve.Data[at]);

        public static Section Of(string head, Lut3D lattice) => new(head, lattice.Data.Length, 3, at => lattice.Data[at]);

        public static IO<Unit> Written(Seq<Section> sections, Func<ReadOnlyMemory<byte>, CancellationToken, ValueTask> write) {
            (Section Section, int First)[] blocks = [.. sections.AsEnumerable().SelectMany(static section =>
                Enumerable.Sequence(0, int.Max(0, section.Count - 1), ValuesPerBlock).Select(first => (section, first)))];
            return Kernels.Ordered(
                blocks.Length,
                (index, text) => {
                    (Section section, int first) = blocks[index];
                    Encoding.UTF8.GetBytes(first is 0 ? section.Head : "", text);
                    Range(first, int.Min(ValuesPerBlock, section.Count - first)).Iter(at => {
                        Span<byte> span = text.GetSpan(32);
                        int written = section.Value(at).TryFormat(span, out int count, default, CultureInfo.InvariantCulture)
                            ? count
                            : throw new InvalidOperationException(string.Create(CultureInfo.InvariantCulture, $"{span.Length} bytes hold no text of {section.Value(at)}"));
                        span[written] = (byte)(at % section.Width == section.Width - 1 ? '\n' : ' ');
                        text.Advance(written + 1);
                    });
                },
                async (_, text, token) => {
                    await write(text.WrittenMemory, token).ConfigureAwait(false);
                    return unit;
                });
        }
    }

    internal static readonly SearchValues<char> s_breaks = SearchValues.Create("\r\n");

    internal static string Spaced(Vector3 value) => string.Create(CultureInfo.InvariantCulture, $"{value.X} {value.Y} {value.Z}");

    internal static Option<T> Single<T>(string text) where T : struct, INumberBase<T>
        => T.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out T value) && T.IsFinite(value) ? Some(value) : None;

    internal static Option<float[]> Numbers(ReadOnlySpan<char> text) {
        using SpanOwner<System.Range> tokens = SpanOwner<System.Range>.Allocate((text.Length + 1) / 2);
        float[] values = GC.AllocateUninitializedArray<float>(text.SplitAny(tokens.Span, ReadOnlySpan<char>.Empty, StringSplitOptions.RemoveEmptyEntries));
        Parsed(text, tokens.Span[..values.Length], values);
        return TensorPrimitives.IsFiniteAll(values) ? values : None;
    }

    internal static Option<Vector3> Triple(string text) => Numbers(text).Bind(static values => values is [var r, var g, var b] ? Some(new Vector3(r, g, b)) : None);

    internal static Option<int> Edged(string text) => Numbers(text).Bind(static held => LutFormat.Sized(held, 1));

    internal static Func<string, Option<Unit>> Worded(string expected)
        => text => string.Equals(string.Join(' ', text.Split([' ', '\t'], StringSplitOptions.RemoveEmptyEntries)), expected, StringComparison.OrdinalIgnoreCase) ? Some(unit) : None;

    internal static Option<(Vector3 Low, Vector3 High)> Interval(string text) => Numbers(text).Bind(static values => values is [var low, var high] ? Some((new Vector3(low), new Vector3(high))) : None);

    private static unsafe void Parsed(ReadOnlySpan<char> text, ReadOnlySpan<System.Range> tokens, Span<float> values) {
        fixed (char* start = text)
            tokens.Into(values, new Number(start));
    }
}
