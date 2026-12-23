using System.Collections.Immutable;
using System.Reflection;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp.Reflection;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DeclaredSignatureRule() : CompilationStartAnalyzer(Descriptors.DeclaredSignature) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> delegateMethods = host.Members(
            $"P:{typeof(Delegate).FullName}.{nameof(Delegate.Method)}", $"O:{typeof(RuntimeReflectionExtensions).FullName}.{nameof(RuntimeReflectionExtensions.GetMethodInfo)}");
        ImmutableArray<ISymbol> dynamicInvokes = host.Members($"O:{typeof(Delegate).FullName}.{nameof(Delegate.DynamicInvoke)}");
        ImmutableArray<ISymbol> parameters = host.Members($"M:{typeof(MethodBase).FullName}.{nameof(MethodBase.GetParameters)}");
        ImmutableArray<ISymbol> length = host.Members($"P:{typeof(Array).FullName}.{nameof(Array.Length)}");
        ImmutableArray<IMethodSymbol> arrays = GetMethods(host.Type(typeof(Enumerable)), nameof(Enumerable.ToArray));
        ImmutableArray<IMethodSymbol> projections = [.. arrays, .. GetMethods(host.Type(typeof(Enumerable)), nameof(Enumerable.Select))];

        IOperation? ArgumentSource(IOperation vector, DataFlow flow)
            => flow.ReachingDefinitions(vector) switch {
                [IArrayCreationOperation { DimensionSizes: [var size], Initializer: null }]
                    when flow.ReachingDefinitions(size) is [IPropertyReferenceOperation { Instance: { } receiver, Property: var property }] && IsOneOf(property, length) => receiver,
                [ICollectionExpressionOperation { Elements: [ISpreadOperation { Operand: var sequence }] }] => sequence,
                [IInvocationOperation materialized] when IsOneOf(materialized.TargetMethod, arrays) => Receiver(materialized),
                _ => null,
            };

        return [
            new AnalyzerAction.MemberReference(dynamicInvokes, (operation, analysis)
                => operation is IInvocationOperation { Instance: { } invoked } call && Argument(call, 0) is { } vector
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && ArgumentSource(vector, flow) is { } sequence
                    && flow.ReachingDefinitions(sequence, value => value is IInvocationOperation projection
                        && IsOneOf(projection.TargetMethod, projections) ? Receiver(projection) : null)
                        is [IInvocationOperation { Instance: { } method } read] && IsOneOf(read.TargetMethod, parameters)
                    && flow.ReachingDefinitions(method) is [var target] && IsOneOf(TargetSymbol(target), delegateMethods)
                    && (target is IInvocationOperation lookup ? Receiver(lookup) : CallGraph.Instance(target)) is { } called && flow.SameOrigin(called, invoked,
                        static property => property is { IsReadOnly: true, GetMethod: { } getter } && IsNonVirtual(getter) && HasBackingField(property))
                        ? [Diagnostic.Create(Descriptors.DeclaredSignature, read.Syntax.GetLocation(), read.Syntax, called.Syntax)]
                        : []),
        ];
    }
}
