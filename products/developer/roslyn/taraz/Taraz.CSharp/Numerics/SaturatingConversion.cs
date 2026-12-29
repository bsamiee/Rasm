using System.Collections.Immutable;
using System.Numerics;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp.Numerics;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SaturatingConversionRule() : CompilationStartAnalyzer(Descriptors.SaturatingConversion) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        NumericTypes runtime = NumericTypes.For(host);
        ImmutableArray<IMethodSymbol> clamps = [.. runtime.IntegerMethods("Clamp"), .. GetMethods(host.Type(typeof(decimal)), "Clamp")];
        ImmutableArray<IMethodSymbol> minimums = runtime.IntegerMethods(nameof(Math.Min));
        bool IsLimit(IOperation? bound, INamedTypeSymbol target, string name, BigInteger limit)
            => bound is not null && (runtime.IntegerConstant(bound) == limit
                || (target.SpecialType is SpecialType.System_Int32 && bound.ConstantValue is { Value: decimal exact } && exact == (int)limit)
                || IsOneOf(TargetSymbol(SkipConversions(bound)), target.GetMembers(name)));

        IOperation? Input(IInvocationOperation call, INamedTypeSymbol target, IntegerRange range, ITypeSymbol source) {
            IOperation? Clamped() => IsLimit(Argument(call, 1), target, nameof(int.MinValue), range.Minimum)
                && IsLimit(Argument(call, 2), target, nameof(int.MaxValue), range.Maximum) ? Argument(call, 0) : null;
            return runtime.Integer(source) switch {
                { } input when input.Contains(range) && IsOneOf(call.TargetMethod, clamps) => Clamped(),
                null when source.SpecialType is SpecialType.System_Decimal && target.SpecialType is SpecialType.System_Int32 && IsOneOf(call.TargetMethod, clamps) => Clamped(),
                { Signed: false } input when input.Contains(range.Maximum) && IsOneOf(call.TargetMethod, minimums)
                    => IsLimit(Argument(call, 1), target, nameof(int.MaxValue), range.Maximum) ? Argument(call, 0)
                        : IsLimit(Argument(call, 0), target, nameof(int.MaxValue), range.Maximum) ? Argument(call, 1) : null,
                _ => null,
            };
        }

        return [
            new AnalyzerAction.Operation([OperationKind.Conversion], (operation, analysis)
                => operation is IConversionOperation {
                    Syntax: CastExpressionSyntax cast, Type: INamedTypeSymbol target, SemanticModel: { } model, IsImplicit: false, Conversion.IsNumeric: var numeric,
                    Operand: IInvocationOperation { Type: { } source } call,
                }
                    && runtime.Integer(target) is { } range && !IsSame(target, source)
                    && (source.SpecialType is not SpecialType.System_Decimal || numeric)
                    && Input(call, target, range, source) is { } input && SymbolEqualityComparer.Default.Equals(SkipConversions(input).Type, source)
                    && GetMethods(target, "CreateSaturating") is [{ IsStatic: true, DeclaredAccessibility: Accessibility.Public, Arity: 1 } create]
                    && !IsCapturedAsSyntax(operation, host)
                        ? [Descriptors.SaturatingConversion.With(cast.GetLocation(), model, [Edits.Replace(cast, $"{target}.{create}({input})")],
                            analysis.CancellationToken, cast, $"{target.ToMinimalDisplayString(model, cast.SpanStart)}.{create.Name}({input.Syntax})")]
                        : []),
        ];
    }
}
