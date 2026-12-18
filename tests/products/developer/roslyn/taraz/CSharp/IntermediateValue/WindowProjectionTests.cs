using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests.CSharp.IntermediateValue;

public sealed class WindowProjectionTests : CodeFixVerifier<IntermediateValueRule, CSharpCodeFix, CSharpCodeFixTest<IntermediateValueRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task AWindowConsumedImmediatelyCanBeProjectedWithoutAnIntermediateArray()
        => VerifyCodeFixAsync(
            """
        using System.Collections.Generic;
        using System.Collections.Immutable;
        using System.Linq;
        using SuperLinq;

        internal static class Charts {
            internal static (float, float)[] Bins(float[] edges) =>
                edges.{|TRZ3055:Window(2)|}.Select(static pair => (pair[0], pair[1])).ToArray();

            internal static int[] Leading(int[] values) =>
                values.{|TRZ3055:WindowLeft(3)|}.Select(static window => window[0]).ToArray();

            internal static int[] Trailing(int[] values) =>
                values.{|TRZ3055:WindowRight(3)|}.Select(static window => window[0]).ToArray();

            internal static List<int> Spread(ImmutableArray<int> values) =>
                values.{|TRZ3055:Window(3)|}.Select(static window => window[2] - window[0]).ToList();

            internal static int[] Differences(int[] values) =>
                [.. values.{|TRZ3055:Window(2)|}.Select(static pair => pair[1] - pair[0])];
        }
        """,
            """
        using System.Collections.Generic;
        using System.Collections.Immutable;
        using System.Linq;
        using SuperLinq;

        internal static class Charts {
            internal static (float, float)[] Bins(float[] edges) =>
                edges.Window(2, static pair => (pair[0], pair[1])).ToArray();

            internal static int[] Leading(int[] values) =>
                values.WindowLeft(3, static window => window[0]).ToArray();

            internal static int[] Trailing(int[] values) =>
                values.WindowRight(3, static window => window[0]).ToArray();

            internal static List<int> Spread(ImmutableArray<int> values) =>
                values.Window(3, static window => window[2] - window[0]).ToList();

            internal static int[] Differences(int[] values) =>
                [.. values.Window(2, static pair => pair[1] - pair[0])];
        }
        """);

    [Fact]
    public Task ReportsWindowsOverStrictSequencesAndNamedArguments()
        => VerifyAnalyzerAsync(
            """
        using System.Linq;
        using SuperLinq;
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal static class Charts {
            internal static Seq<(float, float)> Bins(Seq<float> edges) =>
                toSeq(edges.Strict().AsEnumerable().{|TRZ3055:Window(2)|}.Select(static pair => (pair[0], pair[1]))).Strict();

            internal static int[] Named(int[] values) =>
                Enumerable.Select(selector: static pair => pair[0], source: SuperEnumerable.{|TRZ3055:Window(size: 2, source: values)|}).ToArray();
        }
        """);

    [Fact]
    public Task KeepsDeferredReadersSequenceEffectsAndIndependentWindows()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Collections.Generic;
        using System.Linq;
        using System.Linq.Expressions;
        using System.Runtime.CompilerServices;
        using LanguageExt;
        using SuperLinq;

        internal static class Charts {
            internal static Expression<Func<int[]>> Quoted(int[] values) =>
                () => values.Window(2).Select(static pair => pair[0]).ToArray();

            internal static string Caption(int[] values) =>
                Describe(values.Window(2).Select(static pair => pair[0]).ToArray());

            private static string Describe(int[] values, [CallerArgumentExpression(nameof(values))] string text = "") => text;

            internal static IEnumerable<int> Deferred(int[] values) =>
                values.Window(2).Select(static pair => pair[0]);

            internal static int[] OpenSource(IEnumerable<int> events) =>
                events.Window(2).Select(static pair => pair[0]).ToArray();

            internal static int[] LazySequence(Seq<int> source) =>
                source.AsEnumerable().Window(2).Select(static pair => pair[0] / pair[1]).ToArray();

            internal static IList<int>[] Copies(int[] values) =>
                values.Window(2).Select(static pair => pair).ToArray();

            internal static int[] Visit(int[] values, Func<int, int> mark) =>
                values.Window(2).Select(pair => mark(pair[0])).ToArray();

            internal static int[] Positions(int[] values) =>
                values.Window(2).Select(static (pair, position) => pair[0] + position).ToArray();

            internal static int[] ShortTail(int[] values) =>
                values.WindowLeft(3).Select(static window => window[1]).ToArray();

            internal static int[] ShortHead(int[] values) =>
                values.WindowRight(3).Select(static window => window[1]).ToArray();

            internal static int[] OutOfRange(int[] values) =>
                values.Window(2).Select(static pair => pair[2]).ToArray();

            internal static int[] Configured(int[] values, int size) =>
                values.Window(size).Select(static pair => pair[0]).ToArray();

            internal static Func<int>[] Retained(int[] values) =>
                values.Window(2).Select(static pair => (Func<int>)(() => pair[0])).ToArray();

            internal static int[] ReadOther(Moving values) =>
                values.Window(2).Select(static pair => pair[0]).ToArray();
        }

        internal sealed class Moving {
            internal IEnumerable<int[]> Window(int size) => [[size]];
        }
        """);
}
