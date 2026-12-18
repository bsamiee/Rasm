using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class KdTreeCosineRule() : CompilationStartAnalyzer(Descriptors.KdTreeCosine) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? metrics = host.Type("T:SuperClusterKDTree.DistanceMetrics");
        object? cosine = host.Members("F:SuperClusterKDTree.DistanceMetrics.CosineDistance").OfType<IFieldSymbol>().FirstOrDefault()?.ConstantValue;
        ImmutableArray<ISymbol> distances = host.Members("O:SuperClusterKDTree.KDTree.CosineDistance");
        bool Cosine(IOperation value, OperationAnalysisContext analysis)
            => host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(value) is { IsEmpty: false } origins && origins.All(origin => origin switch {
                IMethodReferenceOperation reference => Among(reference.Method, distances),
                IAnonymousFunctionOperation { Symbol.Parameters: [_, _] parameters, Body: var body }
                    => Sole(body) is IInvocationOperation { Arguments: [_, _] arguments } call && Among(call.TargetMethod, distances)
                    && parameters.All(parameter => arguments.Any(argument => Same(Variable(Stripped(argument.Value)), parameter))),
                _ => false,
            });
        return metrics is null || cosine is null ? [] : [new AnalyzerAction.MemberReference(
            host.Members("O:SuperClusterKDTree.KDTree.Create", "O:SuperClusterKDTree.KDTree`3.#ctor", "P:SuperClusterKDTree.KDTree`3.Metric"),
            (found, analysis) => {
                if (found switch {
                        IInvocationOperation call => call.Arguments.FirstOrDefault(argument => Same(argument.Parameter?.Type, metrics)
                            && host.Flow(argument.Value, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(argument.Value) is { IsEmpty: false } origins
                            && origins.All(origin => origin.ConstantValue is { HasValue: true, Value: var held } && Equals(held, cosine)))?.Value,
                        IObjectCreationOperation made => made.Arguments.FirstOrDefault(argument
                            => argument.Parameter?.Type.TypeKind is TypeKind.Delegate && Cosine(argument.Value, analysis))?.Value,
                        IPropertyReferenceOperation { Parent: ISimpleAssignmentOperation { Value: var value } assigned } reference
                            when assigned.Target == reference && Cosine(value, analysis) => value,
                        _ => null,
                    } is { } metric)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.KdTreeCosine, metric.Syntax.GetLocation()));
            })];
    }
}
