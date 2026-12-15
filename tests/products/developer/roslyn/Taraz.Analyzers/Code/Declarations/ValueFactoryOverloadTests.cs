using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Declarations;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ValueFactoryOverloadTests : CSharpAnalyzerVerifier<ValueFactoryOverloadRule> {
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
            Diagnostic().WithLocation(0).WithLocation(1).WithArguments("Overloads.Fold", "seed", "make"),
            Diagnostic().WithLocation(2).WithLocation(3).WithArguments("Overloads.Step", "fallback", "create"),
            Diagnostic().WithLocation(4).WithLocation(5).WithArguments("Overloads.Batch", "initial", "factory"),
            Diagnostic().WithLocation(6).WithLocation(7).WithArguments("Overloads.Select", "defaultValue", "defaultFactory"),
            Diagnostic().WithLocation(8).WithLocation(9).WithArguments("IContract.Apply", "seed", "make"),
            Diagnostic().WithLocation(10).WithLocation(11).WithArguments("BaseHost.Run", "seed", "make"));

    [Fact]
    public Task KeepsOverloadsThatDifferInMoreThanTheValueAndItsFactory()
        => VerifyAnalyzerAsync(
            """
            using System;

            internal sealed class ClassGeneric<T> {
                internal int Use(T seed, Func<T, int> read) => read(seed);
                internal int Use(Func<T> make, Func<T, int> read) => read(make());
            }

            internal static class SafeOverloads {
                internal static T NoDelegate<T>(T value, int count) => count > 0 ? value : value;
                internal static T NoDelegate<T>(Func<T> factory, int count) => count > 0 ? factory() : factory();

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

                internal static int ExtraOption<T>(T seed, Func<T, int> read) => read(seed);
                internal static int ExtraOption<T>(Func<T> make, Func<T, int> read, int otherwise) => read(make()) + otherwise;

                internal static int Exchange<T>(ref T seed, Func<T, int> read) {
                    int before = read(seed);
                    seed = default!;
                    return before;
                }

                internal static int Exchange<T>(Func<T> make, Func<T, int> read) => read(make());
            }
            """);
}
