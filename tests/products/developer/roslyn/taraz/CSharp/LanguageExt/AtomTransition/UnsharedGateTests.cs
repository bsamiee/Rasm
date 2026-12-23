using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt.AtomTransition;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class UnsharedGateTests : CSharpRuleTest<UnsharedGateRule> {
    [Fact]
    public Task ReportsOnlyLocksOnAnUnsharedGate()
        => VerifyAnalyzerAsync(
            """
        using System.Threading;
        using LanguageExt;

        internal sealed class Counter(Atom<int> state) {
            private readonly object _gate = new();
            private int _version;

            internal void Fresh() {
                lock ({|TNET0901:new object()|}) {
                    state.Swap(static current => current + 1);
                    state.Swap(static current => current + 1);
                }
            }

            internal void Scoped() {
                Lock gate = new();
                using var scope = {|TNET0901:gate|}.EnterScope();
                state.Swap(static current => current + 1);
            }

            internal void Paired() {
                object gate = new();
                Monitor.Enter({|TNET0901:gate|});
                try {
                    state.Swap(static current => current + 1);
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

            internal System.Action Serialized() {
                object gate = new();
                return () => {
                    lock (gate) state.Swap(static current => current + 1);
                };
            }

            internal System.Action Isolated() => () => {
                object gate = new();
                lock ({|TNET0901:gate|}) state.Swap(static current => current + 1);
            };

            internal void Shared(object gate) {
                lock (gate) state.Swap(static current => current + 1);
            }

            internal void Escape(System.Action<object> publish) {
                object gate = new();
                publish(gate);
                lock (gate) state.Swap(static current => current + 1);
            }
        }
        """);
}
