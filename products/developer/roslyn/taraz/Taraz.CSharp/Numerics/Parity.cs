using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.ControlFlow;

namespace Taraz.CSharp.Numerics;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class IntegralParityRule() : CompilationStartAnalyzer(Descriptors.IntegralParity) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? wide = host.Table(static start => new NumericTypes(start)).Int128;
        return [
            new AnalyzerAction.Operation([OperationKind.Binary], (operation, analysis)
                => operation is IBinaryOperation {
                    OperatorKind: BinaryOperatorKind.Remainder, IsLifted: false, ConstantValue.HasValue: false, SemanticModel: { } model, Type: { } type,
                    RightOperand: var divisor,
                } remainder
                    && (remainder.OperatorMethod is null
                        ? type.SpecialType is SpecialType.System_Int32 or SpecialType.System_Int64 or SpecialType.System_IntPtr
                        : IsSame(type, wide))
                    && Numeric.Constant(divisor) is 2d or -2d
                    && Usages(remainder) is [var usage]
                    && ExplicitParent(usage) is IIsPatternOperation {
                        Value: var input, Pattern: var pattern, Syntax: ExpressionSyntax { ContainsDirectives: false } syntax,
                    } test && IsSame(input.Type, type)
                    && TypePatterns.Components(pattern).Any(static part => part is IBinaryPatternOperation)
                    && TypePatterns.Components(pattern).All(static part => part is IBinaryPatternOperation or INegatedPatternOperation or IConstantPatternOperation or IRelationalPatternOperation)
                    && Numeric.Pattern(pattern, 1d, Numeric.Constant) is { } odd && Numeric.Pattern(pattern, -1d, Numeric.Constant) == odd
                    && Numeric.Pattern(pattern, 0d, Numeric.Constant) is { } even && even != odd && !IsCapturedAsSyntax(test, host)
                    && (usage == remainder || (host.Flow(remainder, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(usage) is [var source]
                        && source.Syntax == remainder.Syntax))
                        ? [
                            Descriptors.IntegralParity.With(
                                syntax.GetLocation(), model,
                                [odd ? Edits.Replace(syntax, $"{usage.Syntax} != 0") : Edits.Replace(syntax, $"{usage.Syntax} == 0")],
                                analysis.CancellationToken, syntax, FormattableString.Invariant($"{usage.Syntax} {(odd ? "!=" : "==")} 0")),
                        ]
                        : []),
        ];
    }
}
