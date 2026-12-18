using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.CSharp;
using Xunit;

namespace Taraz.Analyzers.Tests.CSharp.RestatedDeclaration;

public sealed class ValueFactoryOverloadTests : CodeFixVerifier<ValueFactoryOverloadRule, CSharpCodeFix, CSharpCodeFixTest<ValueFactoryOverloadRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task ReportsAValueAndAFactoryOverloadOverTheSameMethodTypeParameter()
        => VerifyAnalyzerAsync(
            """
            using System;

            internal delegate T Producer<T>();

            internal sealed class Overloads {
                internal static int {|#0:Fold|}<T>(T seed, Func<T, int> read) => read(seed);
                internal static int {|#1:Fold|}<T>(Func<T> make, Func<T, int> read) => read(make());

                internal T {|#2:Step|}<T>(Func<int, T> produce, T fallback) => produce(0) ?? fallback;
                internal T {|#3:Step|}<T>(Func<int, T> produce, Func<T> create) => produce(0) ?? create();

                internal static void {|#4:Batch|}<T>(T initial, Action<T[]> consume) => consume([initial]);
                internal static void {|#5:Batch|}<T>(Producer<T> factory, Action<T[]> consume) => consume([factory()]);

                internal static TOut {|#6:Select|}<TIn, TOut>(TIn input, TOut defaultValue, Func<TIn, TOut> map) => map(input) ?? defaultValue;
                internal static TOut {|#7:Select|}<TIn, TOut>(TIn input, Func<TOut> defaultFactory, Func<TIn, TOut> map) => map(input) ?? defaultFactory();
            }

            internal interface IContract {
                int {|#8:Apply|}<T>(T seed, Func<T, int> read);
                int {|#9:Apply|}<T>(Func<T> make, Func<T, int> read);
            }

            internal abstract class BaseHost {
                internal abstract int {|#10:Run|}<T>(T seed, Func<T, int> read);
                internal abstract int {|#11:Run|}<T>(Func<T> make, Func<T, int> read);
            }

            internal sealed class DerivedHost : BaseHost, IContract {
                public int Apply<T>(T seed, Func<T, int> read) => read(seed);
                public int Apply<T>(Func<T> make, Func<T, int> read) => read(make());
                internal override int Run<T>(T seed, Func<T, int> read) => read(seed);
                internal override int Run<T>(Func<T> make, Func<T, int> read) => read(make());
            }

            internal sealed class ExplicitHost : IContract {
                int IContract.Apply<T>(T seed, Func<T, int> read) => read(seed);
                int IContract.Apply<T>(Func<T> make, Func<T, int> read) => read(make());
            }
            """,
            new DiagnosticResult("TRZ3013", DiagnosticSeverity.Error).WithLocation(0).WithLocation(1),
            new DiagnosticResult("TRZ3013", DiagnosticSeverity.Error).WithLocation(2).WithLocation(3),
            new DiagnosticResult("TRZ3013", DiagnosticSeverity.Error).WithLocation(4).WithLocation(5),
            new DiagnosticResult("TRZ3013", DiagnosticSeverity.Error).WithLocation(6).WithLocation(7),
            new DiagnosticResult("TRZ3013", DiagnosticSeverity.Error).WithLocation(8).WithLocation(9),
            new DiagnosticResult("TRZ3013", DiagnosticSeverity.Error).WithLocation(10).WithLocation(11));

    [Fact]
    public Task TheFactoryMustReplaceExactlyOneInputWithoutChangingTheContract()
        => VerifyAnalyzerAsync(
            """
            using System;

            internal sealed class ClassGeneric<T> {
                internal int {|#0:Use|}(T seed, Func<T, int> read) => read(seed);
                internal int {|#1:Use|}(Func<T> make, Func<T, int> read) => read(make());
            }

            internal static class SafeOverloads {
                internal static int ParameterizedFactory<T>(T seed, Func<T, int> read) => read(seed);
                internal static int ParameterizedFactory<T>(Func<int, T> factory, Func<T, int> read) => read(factory(0));

                internal static int UnrelatedDelegate<T, U>(T seed, Func<U, int> read, U item) => seed is not null ? read(item) : 0;
                internal static int UnrelatedDelegate<T, U>(Func<T> make, Func<U, int> read, U item) => make() is not null ? read(item) : 0;

                internal static int SwappedOrdinal<T>(T seed, Func<T, int> read) => read(seed);
                internal static int SwappedOrdinal<T>(Func<T, int> read, Func<T> make) => read(make());

                internal static int DifferentTypeOrdinal<T, U>(T seed, Func<T, int> read) => read(seed);
                internal static int DifferentTypeOrdinal<T, U>(Func<U> make, Func<U, int> read) => read(make());

                internal static int DifferentPolicy<T>(T seed, Func<T, int> read) => read(seed);
                internal static string DifferentPolicy<T>(Func<T> make, Func<T, string> format) => format(make());

                internal static int Limit<T>(T seed, Func<T, int> read, int cap = 1) => Math.Min(cap, read(seed));
                internal static int Limit<T>(Func<T> make, Func<T, int> read, int cap = 2) => Math.Min(cap, read(make()));

                internal static string? Caption<T>(T seed, Func<T, string?> show) => show(seed);
                internal static string Caption<T>(Func<T> make, Func<T, string?> show) => show(make()) ?? "";

                internal static int ExtraOption<T>(T seed, Func<T, int> read) => read(seed);
                internal static int ExtraOption<T>(Func<T> make, Func<T, int> read, int otherwise) => read(make()) + otherwise;

                internal static int Exchange<T>(ref T seed, Func<T, int> read) {
                    int before = read(seed);
                    seed = default!;
                    return before;
                }

                internal static int Exchange<T>(Func<T> make, Func<T, int> read) => read(make());
            }
            """,
            new DiagnosticResult("TRZ3013", DiagnosticSeverity.Error).WithLocation(0).WithLocation(1));
}
