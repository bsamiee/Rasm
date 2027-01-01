using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp.Numerics;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CheckedRangeFoldRule() : CompilationStartAnalyzer(Descriptors.CheckedRangeFold) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        NonnegativeValues values = NonnegativeValues.For(host);
        NumericTypes integers = NumericTypes.For(host);
        IOperation? Unproven(IOperation operand, IOperation limit, OperationAnalysisContext analysis)
            => WrappedValue(operand, limit, integers) is { } value && host.Flow(analysis) is var flow
                && !(integers.Integer(value.Type) is { Signed: true } && values.IsNonnegative(flow, value, analysis.CancellationToken))
                && !(value is IBinaryOperation { OperatorKind: BinaryOperatorKind.Subtract, LeftOperand: var start, RightOperand: var end }
                    && integers.IntegerConstant(end) is { } bound && values.IsAtLeast(flow, start, bound)) ? value : null;

        return [
            new AnalyzerAction.Operation([OperationKind.Binary], (operation, analysis)
                => operation is IBinaryOperation { OperatorMethod: null, IsLifted: false, LeftOperand: var left, RightOperand: var right } && Numeric.IsRelational(operation)
                    && !IsCapturedAsSyntax(operation, host)
                    && (Unproven(left, right, analysis) ?? Unproven(right, left, analysis)) is { } unproven
                        ? [Diagnostic.Create(Descriptors.CheckedRangeFold, operation.Syntax.GetLocation(), operation.Syntax, unproven.Syntax)]
                        : []),
        ];
    }

    private static IOperation? WrappedValue(IOperation operand, IOperation limit, NumericTypes integers)
        => SkipConversions(operand) switch {
            IConversionOperation { IsChecked: true, IsImplicit: false, OperatorMethod: null, ConstantValue.HasValue: false, Operand: var source, Type: var target }
                when integers.Integer(source.Type) is { Signed: true } input
                && integers.Integer(target) is { Signed: false, Bytes: >= sizeof(uint) } output && output.Bytes >= input.Bytes => source,
            IBinaryOperation {
                OperatorKind: BinaryOperatorKind.Subtract, OperatorMethod: null, IsChecked: true, IsLifted: false, RightOperand.ConstantValue.HasValue: true,
                Type.SpecialType: SpecialType.System_UInt32 or SpecialType.System_UInt64 or SpecialType.System_UIntPtr,
            } difference when limit.ConstantValue.HasValue => difference,
            _ => null,
        };
}
