using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.LanguageExt;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ReadThenSwapTests : CSharpAnalyzerVerifier<ReadThenSwapAnalyzer> {
    [Fact]
    public Task RequiresAReachingReadOfTheSameAtom() => VerifyAnalyzerAsync(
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
                int observed = cell.State.Value;
                int next = observed + 1;
                {|#0:cell.State.Swap(_ => next)|};
            }

            internal static void Inline(Atom<int> state) =>
                {|#1:state.Swap(_ => state.Value + 1)|};

            internal static void Aliased(Cell cell) {
                Cell alias = cell;
                int observed = alias.State.Value;
                {|#2:cell.State.Swap(_ => observed + 1)|};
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
                int observed = state.Value;
                return {|#3:state.Swap(_ => observed + 1)|};
            });

            internal static int Converted(Atom<int> state) => {|#4:state.Swap(_ => (int)state + 1)|};
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("cell.State", "cell.State.Value", "Swap").WithOptions(DiagnosticOptions.IgnoreAdditionalLocations),
        Diagnostic().WithLocation(1).WithArguments("state", "state.Value", "Swap").WithOptions(DiagnosticOptions.IgnoreAdditionalLocations),
        Diagnostic().WithLocation(2).WithArguments("cell.State", "alias.State.Value", "Swap").WithOptions(DiagnosticOptions.IgnoreAdditionalLocations),
        Diagnostic().WithLocation(3).WithArguments("state", "state.Value", "Swap").WithOptions(DiagnosticOptions.IgnoreAdditionalLocations),
        Diagnostic().WithLocation(4).WithArguments("state", "(int)state", "Swap").WithOptions(DiagnosticOptions.IgnoreAdditionalLocations));
}
