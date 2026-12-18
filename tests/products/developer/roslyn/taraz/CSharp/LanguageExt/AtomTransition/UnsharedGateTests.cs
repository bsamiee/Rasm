using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt.AtomTransition;

public sealed class UnsharedGateTests : CodeFixVerifier<UnsharedGateRule, CSharpCodeFix, CSharpCodeFixTest<UnsharedGateRule, CSharpCodeFix>, DefaultVerifier> {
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
                lock ({|TRZ1015:new object()|}) {
                    state.Swap(static current => current + 1);
                    state.Swap(static current => current + 1);
                }
            }

            internal void Scoped() {
                Lock gate = new();
                using var scope = {|TRZ1015:gate|}.EnterScope();
                state.Swap(static current => current + 1);
            }

            internal void Paired() {
                object gate = new();
                Monitor.Enter({|TRZ1015:gate|});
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
                lock ({|TRZ1015:gate|}) state.Swap(static current => current + 1);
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
