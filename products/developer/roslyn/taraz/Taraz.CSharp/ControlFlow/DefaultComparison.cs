using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.Collections;
using Taraz.CSharp.LanguageExt;

namespace Taraz.CSharp.ControlFlow;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DefaultComparisonRule() : CompilationStartAnalyzer(Descriptors.DefaultComparison) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? numberBase = host.Type("T:System.Numerics.INumberBase`1");
        string remedy = host.Table(static start => new LanguageExtSymbols(start)).Option is null
            ? "return a nullable value from its producer and match `null`"
            : "return absence from its producer as `Option<A>` and match `None`";
        bool CanBeValueType(ITypeSymbol? type)
            => type is ITypeParameterSymbol { IsReferenceType: false } parameter
            && (numberBase is null || !parameter.ConstraintTypes.Any(constraint => IsSame(constraint, numberBase) || constraint.AllInterfaces.Any(contract => IsSame(contract, numberBase))));
        IEnumerable<Diagnostic> Compared(IOperation comparison, ImmutableArray<IOperation> operands, OperationAnalysisContext analysis)
            => operands.Any(static operand => SkipConversions(operand).Type is ITypeParameterSymbol)
            && operands.Any(operand => SkipConversions(operand) switch {
                IDefaultValueOperation direct => CanBeValueType(direct.Type),
                ILocalReferenceOperation or IParameterReferenceOperation or IConditionalOperation or ICoalesceOperation or ISwitchExpressionOperation
                    or IConditionalAccessOperation or IConversionOperation { OperatorMethod: null }
                    => host.Flow(operand, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(operand) is { IsEmpty: false } origins
                        && origins.All(origin => origin is IDefaultValueOperation && CanBeValueType(origin.Type)),
                _ => false,
            })
                ? [Diagnostic.Create(Descriptors.DefaultComparison, comparison.Syntax.GetLocation(), comparison.Syntax, remedy)]
                : [];
        return [
            new AnalyzerAction.Operation([OperationKind.Binary], (operation, analysis)
                => operation is IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right }
                    ? Compared(operation, [left, right], analysis)
                    : []),
            new AnalyzerAction.MemberReference(
                host.Members(
                    $"O:{typeof(object).FullName}.{nameof(object.Equals)}", $"O:{typeof(object).FullName}.{nameof(ReferenceEquals)}",
                    $"O:{typeof(EqualityComparer<>).FullName}.{nameof(EqualityComparer<>.Equals)}", $"O:{typeof(Comparer<>).FullName}.{nameof(Comparer<>.Compare)}",
                    $"O:{typeof(IEquatable<>).FullName}.{nameof(IEquatable<>.Equals)}", $"O:{typeof(IEqualityComparer<>).FullName}.{nameof(IEqualityComparer<>.Equals)}",
                    $"O:{typeof(IComparer<>).FullName}.{nameof(IComparer<>.Compare)}"),
                (operation, analysis) => operation is IInvocationOperation call
                    ? Compared(call, ComparerContracts.Operands(call), analysis)
                    : []),
        ];
    }
}
