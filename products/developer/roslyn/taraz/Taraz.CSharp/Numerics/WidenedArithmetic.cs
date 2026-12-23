using System.Collections.Immutable;
using System.Numerics;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp.Numerics;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class WidenedProductRule() : CompilationStartAnalyzer(Descriptors.WidenedProduct) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        NumericTypes runtime = host.Table(static start => new NumericTypes(start));
        ImmutableArray<ISymbol> sizes = host.Members("O:System.Runtime.CompilerServices.Unsafe.SizeOf");
        bool IsSize(IOperation operand) => operand is ISizeOfOperation || (operand is IInvocationOperation call && IsOneOf(call.TargetMethod, sizes));
        ImmutableArray<BigInteger> Bounds(IOperation value)
            => runtime.IntegerConstant(value) is { } constant ? [constant]
                : runtime.Integer(SkipConversions(value).Type) is { } range ? [range.Minimum, range.Maximum] : [];

        bool Overflows(IBinaryOperation result, IntegerRange bound)
            => result.OperatorKind switch {
                BinaryOperatorKind.Multiply when !IsSize(SkipConversions(result.LeftOperand)) && !IsSize(SkipConversions(result.RightOperand))
                    => (Bounds(result.LeftOperand), Bounds(result.RightOperand)) is (var left, var right)
                        && left.Any(first => right.Any(second => !bound.Contains(first * second))),
                BinaryOperatorKind.LeftShift => Bounds(result.LeftOperand).Any(left => !bound.Contains(
                    left << (result.RightOperand.ConstantValue is { HasValue: true, Value: int count } ? bound.Shift(count) : bound.Width - 1))),
                _ => false,
            };
        return [
            new AnalyzerAction.Operation([OperationKind.Conversion], (operation, analysis)
                => operation is IConversionOperation {
                    Type: { } target, SemanticModel: { } model,
                    Operand: IBinaryOperation { OperatorMethod: null, IsLifted: false, ConstantValue.HasValue: false, Type: { } narrow } result,
                }
                    && runtime.Integer(narrow) is { } bound
                    && (target.SpecialType is SpecialType.System_Double or SpecialType.System_Decimal
                        ? result is { OperatorKind: BinaryOperatorKind.Multiply, LeftOperand.ConstantValue.HasValue: false, RightOperand.ConstantValue.HasValue: false }
                        : runtime.Integer(target) is { } widened && widened.Width > bound.Width)
                    && Overflows(result, bound) && !IsCapturedAsSyntax(operation, host)
                        ? [
                            Descriptors.WidenedProduct.With(
                                result.Syntax.GetLocation(), model,
                                operation.Syntax is CastExpressionSyntax { Type: var castType, Expression: ParenthesizedExpressionSyntax { Expression: BinaryExpressionSyntax binary } }
                                    && binary == result.Syntax
                                    && (result.OperatorKind is not BinaryOperatorKind.LeftShift || result.RightOperand.ConstantValue is not { HasValue: true, Value: int shift }
                                        || (runtime.Integer(target) is { } widenedTarget && widenedTarget.Shift(shift) == bound.Shift(shift)))
                                        ? [Edits.Replace(operation.Syntax, $"({castType}){binary.Left} {binary.OperatorToken} {binary.Right}")]
                                        : [],
                                analysis.CancellationToken, result.Syntax, narrow.ToDisplayString(s_displayFormat), target.ToDisplayString(s_displayFormat)),
                        ]
                        : []),
        ];
    }
}
