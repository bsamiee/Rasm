using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.LanguageExt;
using Xunit;

namespace Taraz.Analyzers.Tests.LanguageExt.AtomTransition;

public sealed class AtomUnderLockTests : CodeFixVerifier<AtomUnderLockRule, CSharpCodeFix, CSharpCodeFixTest<AtomUnderLockRule, CSharpCodeFix>, DefaultVerifier> {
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
                    {|TRZ1015:state.Swap(static current => current + 1)|};
                    state.Swap(static current => current + 1);
                }
            }

            internal void Scoped() {
                Lock gate = new();
                using var scope = gate.EnterScope();
                {|TRZ1015:state.Swap(static current => current + 1)|};
            }

            internal void Paired() {
                object gate = new();
                Monitor.Enter(gate);
                try {
                    {|TRZ1015:state.Swap(static current => current + 1)|};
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
                lock (gate) {|TRZ1015:state.Swap(static current => current + 1)|};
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
