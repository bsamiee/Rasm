using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;

namespace Taraz.CSharp.Semantics;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class SourceGraph<TMember, TValue>(Func<TMember, CancellationToken, (TValue Value, ImmutableArray<TMember> Calls)> inspect) where TMember : class, ISymbol {
    private readonly ConcurrentDictionary<TMember, (TValue Value, ImmutableArray<TMember> Calls)> _members = new(DeclarationComparer.s_shared);

    internal IEnumerable<TValue> From(TMember root, CancellationToken token) {
        (TValue Value, ImmutableArray<TMember> Calls) Read(TMember member) => _members.GetOrAdd(member, symbol => inspect(symbol, token));
        return TraverseBreadthFirst<TMember>([root], member => Read(member).Calls, DeclarationComparer.s_shared).Select(member => Read(member).Value);
    }
}
