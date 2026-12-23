using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt.AtomTransition;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ReadThenSwapTests : CSharpRuleTest<ReadThenSwapRule> {
    [Fact]
    public Task RequiresAnEarlierReadOfTheSameAtomReachingTheSwap()
        => VerifyAnalyzerAsync(
            """
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal sealed class Cell {
            internal readonly Atom<int> State = Atom(0);
        }

        internal class Cells {
            internal virtual Atom<int> Active { get; } = Atom(0);
        }

        internal sealed class RotatingCells(Atom<int> current, Atom<int> next) : Cells {
            private int reads;

            internal override Atom<int> Active => ++reads == 1 ? current : next;
        }

        internal static class Counters {
            internal static void Increment(Cell cell) {
                int observed = {|#5:cell.State.Value|};
                int next = observed + 1;
                {|#0:cell.State.Swap(_ => next)|};
            }

            internal static void Inline(Atom<int> state) =>
                state.Swap(_ => state.Value + 1);

            internal static void Converted(Atom<int> state) {
                int observed = {|#6:(int)state|};
                {|#1:state.Swap(_ => observed + 1)|};
            }

            internal static void Aliased(Cell cell) {
                Cell alias = cell;
                int observed = {|#7:alias.State.Value|};
                {|#2:cell.State.Swap(_ => observed + 1)|};
            }

            internal static int Label(Atom<int> state) {
                int snapshot = state.Value;
                return state.Swap(current => current + nameof(snapshot).Length);
            }

            internal static void Copy(Cell source, Cell target) {
                int observed = source.State.Value;
                target.State.Swap(_ => observed);
            }

            internal static void Transfer(Cells cells) {
                int observed = cells.Active.Value;
                cells.Active.Swap(_ => observed);
            }

            internal static void Replaced(Cell cell, Cell replacement) {
                int observed = cell.State.Value;
                cell = replacement;
                cell.State.Swap(_ => observed);
            }

            internal static void Reset(Cell cell, int baseline) {
                int observed = cell.State.Value;
                observed = baseline;
                cell.State.Swap(_ => observed);
            }

            internal static int Transaction(Ref<int> state) => atomic(() => {
                int observed = state.Value;
                return state.Swap(_ => observed + 1);
            });

            internal static int ExternalToTransaction(Atom<int> state) => atomic(() => {
                int observed = {|#8:state.Value|};
                return {|#3:state.Swap(_ => observed + 1)|};
            });

            internal static int ConvertedInside(Atom<int> state) => state.Swap(_ => (int)state + 1);
        }
        """,
            new DiagnosticResult("TNET0902", DiagnosticSeverity.Error).WithLocation(0).WithLocation(5),
            new DiagnosticResult("TNET0902", DiagnosticSeverity.Error).WithLocation(1).WithLocation(6),
            new DiagnosticResult("TNET0902", DiagnosticSeverity.Error).WithLocation(2).WithLocation(7),
            new DiagnosticResult("TNET0902", DiagnosticSeverity.Error).WithLocation(3).WithLocation(8));

    [Fact]
    public Task OnlyTheDelegateThatPublishesTheSnapshotCanLoseAConcurrentWrite()
        => VerifyAnalyzerAsync(
            """
            using System;
            using LanguageExt;

            internal static class Ledger {
                internal static int Post(Atom<int> balance, int delta) {
                    int initial = {|#1:balance.Value|};
                    Func<int, int> change = _ => initial + delta;
                    return {|#0:balance.Swap(change)|};
                }

                internal static int Retry(Atom<int> balance, int delta) {
                    int initial = balance.Value;
                    Func<int, int> change = _ => initial + delta;
                    change = current => current + delta;
                    return balance.Swap(change);
                }
            }
            """,
            new DiagnosticResult("TNET0902", DiagnosticSeverity.Error).WithLocation(0).WithLocation(1));
}
