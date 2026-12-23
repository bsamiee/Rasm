using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;
using Taraz.CSharp.Semantics;

namespace Taraz.CSharp.Collections;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class FoldedSumRule() : CompilationStartAnalyzer(Descriptors.FoldedSum) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? enumerable = host.Type(typeof(Enumerable));
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        return [
            new AnalyzerAction.Operation([OperationKind.Invocation], (operation, analysis)
                => operation is IInvocationOperation {
                    Syntax: InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax access }, SemanticModel: { } model,
                    TargetMethod: { Name: nameof(Enumerable.Aggregate) or "Fold" } target,
                } fold
                    && (target.Name is nameof(Enumerable.Aggregate) ? IsSame(target.ContainingType, enumerable) : InAssemblyOf(target, package.Prelude))
                    && target.Parameters.Length == (target.IsExtensionMethod ? 3 : 2)
                    && !IsCapturedAsSyntax(fold, host) && Receiver(fold)?.Syntax == access.Expression
                    && fold.Arguments.FirstOrDefault(static argument => Lambda(argument.Value) is not null) is {
                        Parameter.OriginalDefinition.Type: INamedTypeSymbol { DelegateInvokeMethod: { Parameters: [var left, var right], ReturnType: var state } },
                    } folder
                    && Lambda(folder.Value) is {
                        Symbol: {
                            Parameters: [var head, var tail],
                            ReturnType: { SpecialType: SpecialType.System_Int32 or SpecialType.System_Int64 or SpecialType.System_Double or SpecialType.System_Decimal } total,
                        },
                        Syntax: LambdaExpressionSyntax lambda,
                    } step
                    && (IsSame(left.Type, state), IsSame(right.Type, state)) switch {
                        (true, false) => (Total: head, Item: tail),
                        (false, true) => (Total: tail, Item: head),
                        _ => default,
                    } is ({ } accumulator, { } item)
                    && fold.Arguments.Any(argument => argument != folder && IsSame(argument.Parameter?.OriginalDefinition.Type, state) && argument.Value.ConstantValue.Value switch {
                        0 or 0L => true,
                        double seed => BitConverter.DoubleToInt64Bits(seed) is 0L,
                        decimal seed => decimal.GetBits(seed) is [0, 0, 0, 0],
                        _ => false,
                    })
                    && SingleOperation(step.Body) is IBinaryOperation {
                        OperatorKind: BinaryOperatorKind.Add, OperatorMethod: null or { ContainingType.SpecialType: SpecialType.System_Decimal },
                        LeftOperand: var leftTerm, RightOperand: var rightTerm, IsChecked: var isChecked, Type: var sum,
                    }
                    && IsSame(sum, total)
                    && total.SpecialType is SpecialType.System_Int32 or SpecialType.System_Int64 is var isInteger
                    && (isChecked || !isInteger)
                    && (IsSame(Variable(leftTerm), accumulator) ? rightTerm : isInteger && IsSame(Variable(rightTerm), accumulator) ? leftTerm : null)
                        is { Syntax: ExpressionSyntax body } term
                    && !term.DescendantsAndSelf().Any(part => IsSame(Variable(part), accumulator))
                    && (!body.Ancestors().TakeWhile(ancestor => ancestor != lambda).Any(static ancestor => ancestor is CheckedExpressionSyntax or CheckedStatementSyntax)
                        || !term.DescendantsAndSelf().Any(static part => part is IBinaryOperation or IUnaryOperation or IConversionOperation
                            or ICompoundAssignmentOperation or IIncrementOrDecrementOperation))
                    && item.DeclaringSyntaxReferences is [var reference] && reference.GetSyntax(analysis.CancellationToken) is ParameterSyntax parameter
                    && IsSame(model.GetTypeInfo(body, analysis.CancellationToken).Type, total)
                    && new SelectorCall(access.Expression, body, parameter.Identifier) is var call
                    && call.Bind(model, fold.Syntax.SpanStart, nameof(Enumerable.Sum)) is {
                        Parameters: [{ Type: INamedTypeSymbol { DelegateInvokeMethod.Parameters: [{ Type: var element }] } }], ReturnType: var result,
                    } method
                    && IsSame(method.ContainingType, enumerable) && IsSame(result, total) && SymbolEqualityComparer.Default.Equals(element, item.Type)
                        ? [
                            Descriptors.FoldedSum.With(
                                NameLocation(fold), model, [call.Replace(model, fold.Syntax, method, item)], analysis.CancellationToken, access, access.Expression, item.Name, body),
                        ]
                        : []),
        ];
    }
}
