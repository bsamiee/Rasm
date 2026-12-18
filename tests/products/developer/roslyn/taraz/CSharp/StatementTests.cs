using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests.CSharp;

public sealed class StatementTests : CodeFixVerifier<StatementRule, CSharpCodeFix, CSharpCodeFixTest<StatementRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task ReportsOnlyUnconditionalFallbacksWhoseValuesCanBeLifted()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Threading.Tasks;

        internal static class Loader {
            internal static int Divide(int total, int parts) {
                {|TRZ3119:try|} { return total / parts; }
                catch (Exception) { return -1; }
            }
            internal static string Message(Func<string> read) {
                try { return read(); }
                catch (Exception error) { return $"Failed: {error.Message}"; }
            }
            internal static int Index(int[] values, int index) {
                {|TRZ3119:try|} { return values[index]; }
                catch { return -1; }
            }
            internal static int Unproven(Func<int> read) {
                try { return read(); }
                catch { return -1; }
            }
            internal static int Format(string input) {
                try { return int.Parse(input); }
                catch (FormatException) { return -1; }
            }
            internal static int Filter(Func<int> read, bool ignore) {
                try { return read(); }
                catch (Exception) when (ignore) { return -1; }
            }
            internal static int Cleanup(Func<int> read, Action close) {
                try { return read(); }
                catch { return -1; }
                finally { close(); }
            }
            internal static int First(ReadOnlySpan<int> values) {
                try { return values[0]; }
                catch { return -1; }
            }
            internal static int Restore(Func<int> read, ref int saved) {
                try { return read(); }
                catch { return saved; }
            }
            internal static async Task<int> Wait(Task<int> read) {
                try { return await read; }
                catch { return -1; }
            }
            internal static string Detail(Func<string> read) {
                try { return read(); }
                catch (Exception error) { return error.ToString(); }
            }
        }
        """);

    [Fact]
    public Task AcceptsSpanWritesRefIterationAndOwnedResultArrays()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Buffers;
        using System.Buffers.Binary;
        using System.Globalization;
        using System.IO;
        using System.IO.Hashing;
        using System.Numerics;
        using System.Text;

        internal static class Kernels {
            internal static ulong Hash(ReadOnlySequence<byte> input) {
                XxHash64 hash = new();
                foreach (ReadOnlyMemory<byte> segment in input)
                    hash.Append(segment.Span);
                return hash.GetCurrentHashAsUInt64();
            }

            internal static void Pack(ReadOnlySpan<ushort> values, Span<byte> output) {
                int byteOffset = 0;
                foreach (ushort value in values) {
                    BinaryPrimitives.WriteUInt16BigEndian(output[byteOffset..], value);
                    byteOffset += sizeof(ushort);
                }
            }

            internal static void Unbias(Span<float> values) {
                foreach (ref float value in values)
                    value -= 0.5f;
            }

            internal static Action<Span<int>> Fill(int value) => output => {
                for (int index = 0; index < output.Length; index++)
                    output[index] = value + index;
            };

            internal static Output Increments(ReadOnlySpan<int> values) {
                int[] output = GC.AllocateUninitializedArray<int>(values.Length);
                for (int index = 0; index < output.Length; index++)
                    output[index] = values[index] + 1;
                return new Output(output);
            }

            internal static void Transform(ReadOnlySpan<byte> input, Span<byte> output, bool fill) {
                if (fill)
                    Fill(output);
                else
                    input.CopyTo(output);
            }

            internal static StringBuilder Format(StringBuilder text, ReadOnlySpan<int> input) {
                for (int index = 0; index < input.Length; index++)
                    text.Append(CultureInfo.InvariantCulture, $"{input[index]} ");
                return text;
            }

            internal static void FormatRows(ReadOnlySpan<int> inputs, Span<int> row, int width, Action<ReadOnlySpan<int>> output) {
                for (int start = 0; start < inputs.Length; start += width) {
                    foreach (int value in inputs.Slice(start, width))
                        row.Fill(value);
                    output(row);
                }
            }

            internal static double SumSquares(ReadOnlySpan<double> input) {
                double total = 0;
                foreach (double value in input)
                    total += value * value;
                return total;
            }

            internal static Vector2 Product(ReadOnlySpan<float> rows, ReadOnlySpan<float> columns, ReadOnlySpan<Vector2> samples) {
                Vector2 total = default;
                int offset = 0;
                foreach (float row in rows)
                    foreach (float column in columns)
                        total += samples[offset++] * (row * column);
                return total;
            }

            internal static void ReadPlanes(Stream file, ReadOnlySpan<long> offsets, Span<byte> data, int width) {
                for (int index = 0; index < offsets.Length; index++) {
                    file.Position = offsets[index];
                    file.ReadExactly(data.Slice(index * width, width));
                }
            }

            internal static void Combine(ReadOnlySpan<int> inputs, Span<int> scratch, Span<int> result, Action<int, Span<int>> read) {
                foreach (int input in inputs) {
                    read(input, scratch);
                    for (int index = 0; index < result.Length; index++)
                        result[index] += scratch[index];
                }
            }

            private static void Fill(Span<byte> output) => output.Fill(0);
        }

        internal sealed record Output(ReadOnlyMemory<int> Values);
        """);

    [Fact]
    public Task ReportsUnrelatedChangesEscapedArraysAndImitationWrites()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Globalization;
        using System.IO;
        using System.Text;

        internal static class Kernels {
            internal static void Unread(System.Buffers.ReadOnlySequence<byte> input) {
                {|TRZ3119:foreach|} (ReadOnlyMemory<byte> segment in input)
                    Console.WriteLine("heartbeat");
            }

            internal static int Unrelated(Span<int> destination) {
                int measurements = 0;
                for (int index = 0; index < destination.Length; index++) {
                    destination[index] = index;
                    {|TRZ3119:measurements|}++;
                }
                return measurements;
            }

            internal static int[] Escaped(int length, Action<int[]> publish) {
                int[] output = new int[length];
                publish(output);
                {|TRZ3119:for|} (int index = 0; index < output.Length; index++)
                    output[index] = index;
                return output;
            }

            internal static void FakeWriter(ReadOnlySpan<ushort> values, Span<byte> destination) {
                {|TRZ3119:for|} (int index = 0; index < values.Length; index++)
                    WriteUInt16BigEndian(destination, values[index]);
            }

            internal static void MixedEffects(Span<int> destination, Action<int> publish) {
                {|TRZ3119:for|} (int index = 0; index < destination.Length; index++) {
                    destination[index] = index;
                    publish(index);
                }
            }

            internal static void Nested(Span<int> destination) {
                for (int index = 0; index < destination.Length; index++) {
                    destination[index] = index;
                    Func<int, int> count = static length => {
                        int result = 0;
                        {|TRZ3119:for|} (int at = 0; at < length; at++)
                            {|TRZ3119:result|} += at;
                        return result;
                    };
                    destination[index] += count(index);
                }
            }

            internal static void Different(Span<int> destination, Span<int> unrelated, Action<Span<int>> publish) {
                {|TRZ3119:for|} (int index = 0; index < destination.Length; index++) {
                    destination.Fill(index);
                    publish(unrelated);
                }
            }

            internal static void DifferentBranch(Span<int> destination, bool fill, Action<Span<int>> publish) {
                {|TRZ3119:for|} (int index = 0; index < destination.Length; index++) {
                    if (fill)
                        destination.Fill(index);
                    else
                        publish(destination);
                }
            }

            internal static void DifferentStream(Stream source, Stream other, ReadOnlySpan<long> offsets, Span<byte> data, int width) {
                {|TRZ3119:for|} (int index = 0; index < offsets.Length; index++) {
                    other.Position = offsets[index];
                    source.ReadExactly(data.Slice(index * width, width));
                }
            }

            internal static void UnusedScratch(ReadOnlySpan<int> inputs, Span<int> scratch, Span<int> result, Action<int, Span<int>> read) {
                {|TRZ3119:foreach|} (int input in inputs) {
                    read(input, scratch);
                    for (int index = 0; index < result.Length; index++)
                        result[index] += input;
                }
            }

            internal static int LastSample(ReadOnlySpan<int> input, Span<int> destination) {
                int sample = 0;
                for (int index = 0; index < destination.Length; index++) {
                    destination[index] = index + 1;
                    {|TRZ3119:sample|} = input[index];
                }
                return sample;
            }

            internal static void Publish(StringBuilder text, ReadOnlySpan<int> input, Action<StringBuilder> send) {
                {|TRZ3119:for|} (int index = 0; index < input.Length; index++) {
                    text.Append(CultureInfo.InvariantCulture, $"{input[index]} ");
                    send(text);
                }
            }

            private static void WriteUInt16BigEndian(Span<byte> destination, ushort value) { }
        }
        """);

    [Fact]
    public Task AcceptsImmediateSdkActionWithoutLosingStatementDiagnostics()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Runtime.InteropServices;
        using SkiaSharp;

        internal static class Drawing {
            internal static void Clear(bool refresh, SKCanvas canvas) {
                if (refresh)
                    ClearCanvas();

                void ClearCanvas() => canvas.Clear();
            }

            internal static void Layer(SKCanvas canvas, SKPaint paint, bool blend) {
                using SKAutoCanvasRestore scope = new(canvas, true);
                if (blend)
                    canvas.SaveLayer(paint);
                canvas.DrawPaint(paint);
            }

            internal static void Duplicate(bool refresh, Action draw) {
                if (refresh) {
                    draw();
                    draw();
                }
            }

            internal static void Unused(bool refresh, Action draw) {
                if (refresh)
                    Opaque(draw);
            }

            private static void Opaque(Action draw) => draw();

            internal static bool Adopt(Func<bool> take, Action release) {
                bool adopted = false;
                try {
                    adopted = take();
                    return adopted;
                }
                finally {
                    if (!adopted)
                        release();
                }
            }

            internal static void Release(bool acquired, nint handle, IDisposable? resource) {
                if (acquired)
                    Free(resource);
                else
                    _ = NativeRelease(handle);
            }

            private static void Free(IDisposable? resource) => resource?.Dispose();

            [DllImport("native")]
            private static extern int NativeRelease(nint handle);

            internal static unsafe int First(ReadOnlySpan<int> values, bool pinned) {
                if (pinned && values.Length > 0) {
                    fixed (int* first = values)
                        return *first;
                }
                return values.IsEmpty ? 0 : values[0];
            }

            internal static void Close(object gate, Func<IDisposable> take) {
                IDisposable ownership;
                lock (gate)
                    ownership = take();
                ownership.Dispose();
            }

            internal static void Replace(object gate, Func<IDisposable> take) {
                IDisposable ownership;
                lock (gate) {
                    {|TRZ3119:ownership|} = take();
                    {|TRZ3119:ownership|} = take();
                }
                ownership.Dispose();
            }

            internal static void Overwrite(Func<bool> take, Action release) {
                bool adopted = false;
                try {
                    {|TRZ3119:adopted|} = take();
                    {|TRZ3119:adopted|} = take();
                }
                finally {
                    if (!adopted)
                        release();
                }
            }
        }
        """);

    [Fact]
    public Task AnOverrideMayRepeatAHostActionButMustExpressAnAccumulationAsAFold()
        => VerifyAnalyzerAsync(
            """
        using System.Diagnostics;
        using System.IO;

        internal sealed class Summed : TraceListener {
            public override void Write(string? message) {
                double total = 0;
                {|TRZ3119:foreach|} (double value in new[] { 1d, 2d })
                    {|TRZ3119:total|} += value;
                _ = total;
            }

            public override void WriteLine(string? message) { }
        }

        internal sealed class Markers(string[] lines, TextWriter writer) : TraceListener {
            public override void Write(string? message) {
                if (lines.Length == 1)
                    writer.WriteLine(lines[0]);
                foreach (string line in lines)
                    writer.WriteLine(line);
            }

            public override void WriteLine(string? message) { }
        }
        """);

    [Fact]
    public Task ALoopStaysWhenItsWholeBodyHandsEachItemToACallThatReturnsNothingWhateverItsOwnerReturns()
        => VerifyAnalyzerAsync(
            """
        using System.Collections.Generic;
        using System.IO;
        using System.Threading;
        using System.Threading.Tasks;

        internal sealed class Copied(string[] lines, TextWriter writer) : MemoryStream {
            public override Task FlushAsync(CancellationToken token) {
                foreach (string line in lines)
                    writer.WriteLine(line);
                return Task.CompletedTask;
            }
        }

        internal static class Reports {
            internal static int Printed(string[][] pages, TextWriter writer) {
                foreach (string[] page in pages)
                    foreach (string line in page)
                        writer.WriteLine(line);
                return pages.Length;
            }

            internal static List<string> Collected(string[] lines) {
                List<string> rows = new();
                {|TRZ3119:foreach|} (string line in lines)
                    rows.Add(line);
                return rows;
            }

            internal static void Handed(IEnumerable<string> lines, System.Action<string> sink) {
                foreach (string line in lines)
                    sink(line);
            }

            internal static IEnumerable<string> Unfolded(string? seed, System.Func<string, string?> next) {
                for (string? item = seed; item is not null; item = next(item))
                    yield return item;
            }

            internal static IEnumerable<string> Trimmed(string[] lines) {
                {|TRZ3119:foreach|} (string line in lines)
                    yield return line.Trim();
            }

            internal static void Repeated(string[] lines, TextWriter writer) {
                {|TRZ3119:foreach|} (string line in lines) {
                    writer.WriteLine(line);
                    writer.WriteLine();
                }
            }
        }
        """);

    [Fact]
    public Task ALocalWrittenInsideAnIterationCallbackIsLeftToTheCapturedWriteRule()
        => VerifyAnalyzerAsync(
            """
        using System.Collections.Generic;

        internal static class Totals {
            internal static int Summed(List<int> values) {
                int total = 0;
                values.ForEach(value => total += value);
                return total;
            }

            internal static void Own(List<int> values)
                => values.ForEach(value => {
                    int doubled = value;
                    {|TRZ3119:doubled|} += value;
                    System.Console.WriteLine(doubled);
                });
        }
        """);

    [Fact]
    public Task ADelegatedBufferWriteMustReachTheDestinationOfThisLoop()
        => new CSharpCodeFixTest<StatementRule, CSharpCodeFix> {
            TestState = { Sources = {
                ("/Kernels.cs", """
            using System;

            internal static class Kernels {
                internal static void Copy(ReadOnlySpan<int> source, Span<int> output) {
                    for (int i = 0; i < source.Length; i++)
                        Encoder.Store(value: source[i], index: i, destination: output);
                }

                internal static void Lost(ReadOnlySpan<int> source, Span<int> output) {
                    {|TRZ3119:for|} (int i = 0; i < source.Length; i++)
                        Encoder.StoreCopy(value: source[i], index: i, destination: output);
                }
            }
            """),
                ("/Encoder.cs", """
            using System;

            internal static class Encoder {
                internal static void Store(Span<int> destination, int index, int value) => destination[index] = value;
                internal static void StoreCopy(Span<int> destination, int index, int value) {
                    Span<int> copy = destination.ToArray();
                    copy[index] = value;
                }
            }
            """),
            }, },
        }.RunAsync(TestContext.Current.CancellationToken);
}
