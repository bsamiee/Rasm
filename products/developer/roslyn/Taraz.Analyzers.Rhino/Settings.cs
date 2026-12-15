using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class UncheckedKeyReadRule() : RuleSource(Descriptors.s_uncheckedKeyRead) {
    internal override IEnumerable<Rule> Rules(Host host) {
        KeyReads reads = host.Table(static held => new KeyReads(held));
        return [new Rule.Call([.. reads.Attempts.Keys], (found, analysis) => {
            if (Read(found) is ({ } receiver, { } key, var member)
                && reads.Attempts.TryGetValue(Declaration(member), out ImmutableArray<ISymbol> attempts)
                && !Written(found) && !Quoted(found, host)
                && host.Flow(found, analysis.GetControlFlowGraph()) is var flow
                && !Enumerated(reads, flow, receiver, key)
                && !flow.Guarded(found, (condition, outcome) => outcome && Tested(reads, flow, condition, receiver, key)))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_uncheckedKeyRead, found.Syntax.GetLocation(), found.Syntax, Label(attempts[0])));
        })];
    }

    private static (IOperation? Receiver, IOperation? Key, ISymbol Member)? Read(IOperation found)
        => found switch {
            IInvocationOperation call => (call.Instance, Argument(call, 0), call.TargetMethod),
            IPropertyReferenceOperation { Arguments: [var key] } indexer => (indexer.Instance, key.Value, indexer.Property),
            _ => null,
        };

    private static bool Tested(KeyReads reads, Flow flow, IOperation condition, IOperation receiver, IOperation key)
        => Stripped(condition) is IInvocationOperation { Instance: { } tested } test && reads.Tests.Contains(Declaration(test.TargetMethod))
        && Alike(flow, tested, receiver) && Argument(test, 0) is { } given && Alike(flow, given, key);

    private static bool Enumerated(KeyReads reads, Flow flow, IOperation receiver, IOperation key)
        => Variable(Stripped(key)) is { } variable && Ancestor<IOperation>(key, held => held switch {
            IForEachLoopOperation { Collection: var source } loop => loop.Locals.Any(local => Same(local, variable)) && Listed(reads, flow, source, receiver),
            IAnonymousFunctionOperation lambda => lambda.Symbol.Parameters.Any(parameter => Same(parameter, variable))
                && Ancestor<IInvocationOperation>(lambda, static _ => true) is { } query && Receiver(query) is { } source && Listed(reads, flow, source, receiver),
            _ => false,
        }) is not null;

    private static bool Listed(KeyReads reads, Flow flow, IOperation source, IOperation receiver)
        => Stripped(source) is IPropertyReferenceOperation { Instance: { } owner } keys && Among(keys.Property, reads.Keys) && Alike(flow, owner, receiver);

    private static bool Alike(Flow flow, IOperation first, IOperation second)
        => (Stripped(first), Stripped(second)) switch {
            ( { ConstantValue: { HasValue: true, Value: var held } }, { ConstantValue: { HasValue: true, Value: var other } }) => Equals(held, other),
            (IInstanceReferenceOperation, IInstanceReferenceOperation) => true,
            (IMemberReferenceOperation { Instance: var outer } left, IMemberReferenceOperation { Instance: var other } right)
                => left is not IPropertyReferenceOperation { Arguments.IsEmpty: false } && Same(left.Member, right.Member)
                && (outer is null ? other is null : other is not null && Alike(flow, outer, other)),
            (var left, var right) => Variable(left) is { } variable && Same(variable, Variable(right))
                && flow.Holding(left).Definitions(left).ToImmutableHashSet().SetEquals(flow.Holding(right).Definitions(right)),
        };

    private sealed record KeyReads(Host Host) {
        internal ImmutableDictionary<ISymbol, ImmutableArray<ISymbol>> Attempts { get; } = Host.Table(static held => new RhinoSdk(held)).Attempts.SetItems(
            from indexer in Host.Members("P:Rhino.Collections.ArchivableDictionary.Item(System.String)")
            select new KeyValuePair<ISymbol, ImmutableArray<ISymbol>>(indexer, Host.Members("M:Rhino.Collections.ArchivableDictionary.TryGetValue(System.String,System.Object@)")));

        internal ImmutableArray<ISymbol> Keys { get; } = Host.Members("P:Rhino.PersistentSettings.Keys", "P:Rhino.Collections.ArchivableDictionary.Keys");

        internal ImmutableHashSet<ISymbol> Tests => field ??= [
            with(SymbolEqualityComparer.Default),
            .. Host.Members("M:Rhino.PersistentSettings.ContainsKey(System.String)", "M:Rhino.Collections.ArchivableDictionary.ContainsKey(System.String)"),
            .. Attempts.Values.SelectMany(static attempts => attempts),
        ];
    }
}
