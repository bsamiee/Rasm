using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.LanguageExt;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class AtomUnderLockTests : CSharpAnalyzerVerifier<AtomUnderLockAnalyzer> {
    [Fact]
    public Task ReportsOnlyLocksOnAnUnsharedGate() => VerifyAnalyzerAsync(
        """
        using System.Threading;
        using LanguageExt;

        internal sealed class Counter(Atom<int> state) {
            private readonly object _gate = new();
            private int _version;

            internal void Fresh() {
                lock (new object()) {
                    {|#0:state.Swap(static current => current + 1)|};
                    state.Swap(static current => current + 1);
                }
            }

            internal void Scoped() {
                Lock gate = new();
                using var scope = gate.EnterScope();
                {|#1:state.Swap(static current => current + 1)|};
            }

            internal void Paired() {
                object gate = new();
                Monitor.Enter(gate);
                try {
                    {|#2:state.Swap(static current => current + 1)|};
                } finally {
                    Monitor.Exit(gate);
                }
            }

            internal void Commit() {
                lock (_gate) {
                    state.Swap(static current => current + 1);
                    _version++;
                }
            }

            internal (int Version, int Value) Read() {
                lock (_gate) {
                    return (_version, state.Value);
                }
            }

            internal void Shared(object gate) {
                lock (gate) state.Swap(static current => current + 1);
            }

            internal void Escape(System.Action<object> publish) {
                object gate = new();
                publish(gate);
                lock (gate) state.Swap(static current => current + 1);
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("state.Swap(static current => current + 1)").WithOptions(DiagnosticOptions.IgnoreAdditionalLocations),
        Diagnostic().WithLocation(1).WithArguments("state.Swap(static current => current + 1)").WithOptions(DiagnosticOptions.IgnoreAdditionalLocations),
        Diagnostic().WithLocation(2).WithArguments("state.Swap(static current => current + 1)").WithOptions(DiagnosticOptions.IgnoreAdditionalLocations));
}
