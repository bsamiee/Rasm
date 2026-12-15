using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class StatementTests : CSharpAnalyzerVerifier<StatementRule> {
    [Fact]
    public Task ReportsOnlyUnconditionalFallbacksWhoseValuesCanBeLifted() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Threading.Tasks;

        internal static class Loader {
            internal static int Divide(int total, int parts) {
                {|#0:try|} { return total / parts; }
                catch (Exception) { return -1; }
            }
            internal static string Message(Func<string> read) {
                try { return read(); }
                catch (Exception error) { return $"Failed: {error.Message}"; }
            }
            internal static int Index(int[] values, int index) {
                {|#1:try|} { return values[index]; }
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
        """,
        Diagnostic().WithLocation(0).WithArguments("try", "result fallback", "`Try.lift` with `Run().IfFail(...)`"),
        Diagnostic().WithLocation(1).WithArguments("try", "result fallback", "`Try.lift` with `Run().IfFail(...)`"));

    [Fact]
    public Task AcceptsSpanWritesRefIterationAndOwnedResultArrays() => VerifyAnalyzerAsync(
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
    public Task ReportsUnrelatedChangesEscapedArraysAndImitationWrites() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Globalization;
        using System.IO;
        using System.Text;

        internal static class Kernels {
            internal static void Unread(System.Buffers.ReadOnlySequence<byte> input) {
                {|#13:foreach|} (ReadOnlyMemory<byte> segment in input)
                    Console.WriteLine("heartbeat");
            }

            internal static int Unrelated(Span<int> destination) {
                int measurements = 0;
                for (int index = 0; index < destination.Length; index++) {
                    destination[index] = index;
                    {|#0:measurements|}++;
                }
                return measurements;
            }

            internal static int[] Escaped(int length, Action<int[]> publish) {
                int[] output = new int[length];
                publish(output);
                {|#1:for|} (int index = 0; index < output.Length; index++)
                    output[index] = index;
                return output;
            }

            internal static void FakeWriter(ReadOnlySpan<ushort> values, Span<byte> destination) {
                {|#2:for|} (int index = 0; index < values.Length; index++)
                    WriteUInt16BigEndian(destination, values[index]);
            }

            internal static void MixedEffects(Span<int> destination, Action<int> publish) {
                {|#3:for|} (int index = 0; index < destination.Length; index++) {
                    destination[index] = index;
                    publish(index);
                }
            }

            internal static void Nested(Span<int> destination) {
                for (int index = 0; index < destination.Length; index++) {
                    destination[index] = index;
                    Func<int, int> count = static length => {
                        int result = 0;
                        {|#4:for|} (int at = 0; at < length; at++)
                            {|#5:result|} += at;
                        return result;
                    };
                    destination[index] += count(index);
                }
            }

            internal static void Different(Span<int> destination, Span<int> unrelated, Action<Span<int>> publish) {
                {|#6:for|} (int index = 0; index < destination.Length; index++) {
                    destination.Fill(index);
                    publish(unrelated);
                }
            }

            internal static void DifferentBranch(Span<int> destination, bool fill, Action<Span<int>> publish) {
                {|#7:for|} (int index = 0; index < destination.Length; index++) {
                    {|#8:if|} (fill)
                        destination.Fill(index);
                    else
                        publish(destination);
                }
            }

            internal static void DifferentStream(Stream source, Stream other, ReadOnlySpan<long> offsets, Span<byte> data, int width) {
                {|#9:for|} (int index = 0; index < offsets.Length; index++) {
                    other.Position = offsets[index];
                    source.ReadExactly(data.Slice(index * width, width));
                }
            }

            internal static void UnusedScratch(ReadOnlySpan<int> inputs, Span<int> scratch, Span<int> result, Action<int, Span<int>> read) {
                {|#10:foreach|} (int input in inputs) {
                    read(input, scratch);
                    for (int index = 0; index < result.Length; index++)
                        result[index] += input;
                }
            }

            internal static int LastSample(ReadOnlySpan<int> input, Span<int> destination) {
                int sample = 0;
                for (int index = 0; index < destination.Length; index++) {
                    destination[index] = index + 1;
                    {|#11:sample|} = input[index];
                }
                return sample;
            }

            internal static void Publish(StringBuilder text, ReadOnlySpan<int> input, Action<StringBuilder> send) {
                {|#12:for|} (int index = 0; index < input.Length; index++) {
                    text.Append(CultureInfo.InvariantCulture, $"{input[index]} ");
                    send(text);
                }
            }

            private static void WriteUInt16BigEndian(Span<byte> destination, ushort value) { }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("measurements", "reassigned local", "one binding per value, or `with` for a changed copy"),
        Diagnostic().WithLocation(1).WithArguments("for", "loop", "a query or `Fold`"),
        Diagnostic().WithLocation(2).WithArguments("for", "loop", "a query or `Fold`"),
        Diagnostic().WithLocation(3).WithArguments("for", "loop", "a query or `Fold`"),
        Diagnostic().WithLocation(4).WithArguments("for", "loop", "a query or `Fold`"),
        Diagnostic().WithLocation(5).WithArguments("result", "reassigned local", "one binding per value, or `with` for a changed copy"),
        Diagnostic().WithLocation(6).WithArguments("for", "loop", "a query or `Fold`"),
        Diagnostic().WithLocation(7).WithArguments("for", "loop", "a query or `Fold`"),
        Diagnostic().WithLocation(8).WithArguments("if", "statement conditional", "a `switch` or `?:` expression"),
        Diagnostic().WithLocation(9).WithArguments("for", "loop", "a query or `Fold`"),
        Diagnostic().WithLocation(10).WithArguments("foreach", "loop", "a query or `Fold`"),
        Diagnostic().WithLocation(11).WithArguments("sample", "reassigned local", "one binding per value, or `with` for a changed copy"),
        Diagnostic().WithLocation(12).WithArguments("for", "loop", "a query or `Fold`"),
        Diagnostic().WithLocation(13).WithArguments("foreach", "loop", "a query or `Fold`"));

    [Fact]
    public Task AcceptsImmediateSdkActionWithoutLosingStatementDiagnostics() => VerifyAnalyzerAsync(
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
                {|#0:if|} (refresh) {
                    draw();
                    draw();
                }
            }

            internal static void Unused(bool refresh, Action draw) {
                {|#1:if|} (refresh)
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
                    {|#2:ownership|} = take();
                    {|#3:ownership|} = take();
                }
                ownership.Dispose();
            }

            internal static void Overwrite(Func<bool> take, Action release) {
                bool adopted = false;
                try {
                    {|#4:adopted|} = take();
                    {|#5:adopted|} = take();
                }
                finally {
                    if (!adopted)
                        release();
                }
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("if", "statement conditional", "a `switch` or `?:` expression"),
        Diagnostic().WithLocation(1).WithArguments("if", "statement conditional", "a `switch` or `?:` expression"),
        Diagnostic().WithLocation(2).WithArguments("ownership", "reassigned local", "one binding per value, or `with` for a changed copy"),
        Diagnostic().WithLocation(3).WithArguments("ownership", "reassigned local", "one binding per value, or `with` for a changed copy"),
        Diagnostic().WithLocation(4).WithArguments("adopted", "reassigned local", "one binding per value, or `with` for a changed copy"),
        Diagnostic().WithLocation(5).WithArguments("adopted", "reassigned local", "one binding per value, or `with` for a changed copy"));

    [Fact]
    public Task ReportsAnAccumulatingLoopInAHostOverrideAndKeepsADrawingLoopOfOneHostCall() => VerifyAnalyzerAsync(
        """
        using Grasshopper2.Components;
        using Grasshopper2.Doc;
        using Grasshopper2.UI;
        using Rhino.Display;
        using Rhino.Geometry;

        internal sealed class Summed : Component {
            internal Summed() : base(Nomen.Empty) { }

            protected override void AddInputs(InputAdder inputs) { }

            protected override void AddOutputs(OutputAdder outputs) { }

            protected override void Process(IDataAccess access) {
                double total = 0;
                {|#0:foreach|} (double value in new[] { 1d, 2d })
                    {|#1:total|} += value;
                _ = total;
            }
        }

        internal sealed class Markers(Point3d[] points) : DisplayConduit {
            protected override void DrawForeground(DrawEventArgs e) {
                foreach (Point3d point in points)
                    e.Display.DrawPoint(point);
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("foreach", "loop", "a query or `Fold`"),
        Diagnostic().WithLocation(1).WithArguments("total", "reassigned local", "one binding per value, or `with` for a changed copy"));
}
