using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class UncheckedKeyReadRule() : RuleSource(Descriptors.s_uncheckedKeyRead) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        RhinoSdk sdk = host.Table(static held => new RhinoSdk(held));
        return [new Rule.Call([.. sdk.Attempts.Keys], (found, analysis) => {
            if (Read(found) is ({ } receiver, { } key, var member)
                && sdk.Attempts.TryGetValue(Declaration(member), out ImmutableArray<ISymbol> attempts)
                && !Written(found) && !Quoted(found, host)
                && host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                && !Enumerated(sdk, flow, receiver, key)
                && !flow.Guarded(found, (condition, outcome) => outcome && Tested(sdk, flow, condition, receiver, key)))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_uncheckedKeyRead, found.Syntax.GetLocation(), found.Syntax, Label(attempts[0])));
        })];
    }

    private static (IOperation? Receiver, IOperation? Key, ISymbol Member)? Read(IOperation found)
        => found switch {
            IInvocationOperation call => (call.Instance, Argument(call, 0), call.TargetMethod),
            IPropertyReferenceOperation { Arguments: [var key] } indexer => (indexer.Instance, key.Value, indexer.Property),
            _ => null,
        };

    private static bool Tested(RhinoSdk sdk, Flow flow, IOperation condition, IOperation receiver, IOperation key)
        => Stripped(condition) is IInvocationOperation { Instance: { } tested } test && sdk.KeyTests.Contains(Declaration(test.TargetMethod))
        && Equivalent(flow, tested, receiver) && Argument(test, 0) is { } given && Equivalent(flow, given, key);

    private static bool Enumerated(RhinoSdk sdk, Flow flow, IOperation receiver, IOperation key)
        => Variable(Stripped(key)) is { } variable && Ancestor<IOperation>(key, held => held switch {
            IForEachLoopOperation { Collection: var source } loop => loop.Locals.Any(local => Same(local, variable)) && Listed(sdk, flow, source, receiver),
            IAnonymousFunctionOperation lambda => lambda.Symbol.Parameters.Any(parameter => Same(parameter, variable))
                && Ancestor<IInvocationOperation>(lambda, static _ => true) is { } query && Receiver(query) is { } source && Listed(sdk, flow, source, receiver),
            _ => false,
        }) is not null;

    private static bool Listed(RhinoSdk sdk, Flow flow, IOperation source, IOperation receiver)
        => Stripped(source) is IPropertyReferenceOperation { Instance: { } owner } keys && Among(keys.Property, sdk.Keys) && Equivalent(flow, owner, receiver);

    private static bool Equivalent(Flow flow, IOperation first, IOperation second)
        => (Stripped(first), Stripped(second)) switch {
            ( { ConstantValue: { HasValue: true, Value: var held } }, { ConstantValue: { HasValue: true, Value: var other } }) => Equals(held, other),
            (IInstanceReferenceOperation, IInstanceReferenceOperation) => true,
            (IMemberReferenceOperation { Instance: var outer } left, IMemberReferenceOperation { Instance: var other } right)
                => left is not IPropertyReferenceOperation { Arguments.IsEmpty: false } && Same(left.Member, right.Member)
                && (outer is null ? other is null : other is not null && Equivalent(flow, outer, other)),
            (var left, var right) => Variable(left) is { } variable && Same(variable, Variable(right))
                && flow.Holding(left).Definitions(left).ToImmutableHashSet().SetEquals(flow.Holding(right).Definitions(right)),
        };
}
