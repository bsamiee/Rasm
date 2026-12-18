using System.Collections.Immutable;
using System.Globalization;
using System.Numerics;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.CSharp;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Numeric {
    internal static bool? Compare(BinaryOperatorKind kind, double? left, double? right)
        => (left, right) is (double first, double second)
            ? kind switch {
                BinaryOperatorKind.Equals => first == second,
                BinaryOperatorKind.NotEquals => first != second,
                BinaryOperatorKind.LessThan => first < second,
                BinaryOperatorKind.LessThanOrEqual => first <= second,
                BinaryOperatorKind.GreaterThan => first > second,
                BinaryOperatorKind.GreaterThanOrEqual => first >= second,
                _ => null,
            }
            : null;

    internal static bool? Pattern(IPatternOperation pattern, double? value, Func<IOperation, double?> number)
        => pattern switch {
            IDiscardPatternOperation or IDeclarationPatternOperation { MatchesNull: true } => true,
            IConstantPatternOperation constant => Compare(BinaryOperatorKind.Equals, value, number(constant.Value)),
            IRelationalPatternOperation relation => Compare(relation.OperatorKind, value, number(relation.Value)),
            INegatedPatternOperation negated => !Pattern(negated.Pattern, value, number),
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.And } both => Pattern(both.LeftPattern, value, number) & Pattern(both.RightPattern, value, number),
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either => Pattern(either.LeftPattern, value, number) | Pattern(either.RightPattern, value, number),
            _ => null,
        };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class IntegralParityRule() : CompilationStartAnalyzer(Descriptors.IntegralParity) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<IPropertySymbol> measures = [
            .. new[] { typeof(Array), typeof(string), typeof(Span<>), typeof(ReadOnlySpan<>), typeof(Memory<>), typeof(ReadOnlyMemory<>),
                    typeof(ICollection<>), typeof(IReadOnlyCollection<>), typeof(System.Collections.ICollection) }
                .Select(host.Type).OfType<INamedTypeSymbol>().SelectMany(static type => type.GetMembers().OfType<IPropertySymbol>())
                .Where(static property => property.Name is nameof(Array.Length) or nameof(Array.LongLength) or nameof(ICollection<>.Count)),
        ];
        return [new AnalyzerAction.SyntaxNode([SyntaxKind.ModuloExpression], (node, analysis) => {
            if (node is BinaryExpressionSyntax {
                    Parent: BinaryExpressionSyntax or IsPatternExpressionSyntax or ParenthesizedExpressionSyntax,
                } remainder
                && analysis.SemanticModel.GetOperation(remainder, analysis.CancellationToken) is IBinaryOperation {
                    IsLifted: false, OperatorMethod: null, ConstantValue.HasValue: false,
                    Type.SpecialType: SpecialType.System_Int32 or SpecialType.System_Int64 or SpecialType.System_IntPtr,
                    LeftOperand: var dividend, RightOperand: var divisor,
                } arithmetic
                && Small(divisor) is 2 or -2
                && Stripped(dividend) is { Type.SpecialType: not (SpecialType.System_Byte or SpecialType.System_UInt16 or SpecialType.System_Char or SpecialType.System_UInt32) }
                    && !(Stripped(dividend) is IPropertyReferenceOperation property && Fulfilled(property.Property).Any(member => Among(member, measures)))
                && Chain<IOperation>(arithmetic, static held => held.Parent is IConversionOperation { IsImplicit: true, OperatorMethod: null } ? held.Parent : null)
                    .Last().Parent is
                    { Syntax: ExpressionSyntax { ContainsDirectives: false } tested } test
                && Test(test, arithmetic, value: 1) is { } odd && Test(test, arithmetic, value: 0) is { } even && even != odd
                && Test(test, arithmetic, value: -1) is { } negative && negative != odd
                && !Quoted(test, host))
                analysis.ReportDiagnostic(Descriptors.IntegralParity.With(
                    tested.GetLocation(), analysis.SemanticModel,
                    [odd ? Edits.Replace(tested, $"{remainder} != 0") : Edits.Replace(tested, $"{remainder} == 0")],
                    analysis.CancellationToken, tested, dividend.Syntax, FormattableString.Invariant($"{remainder} {(odd ? "!=" : "==")} 0")));
        })];
    }

    private static int? Small(IOperation value)
        => Stripped(value).ConstantValue is { HasValue: true, Value: var constant }
            ? constant switch {
                sbyte held => held,
                byte held => held,
                short held => held,
                ushort held => held,
                int held => held,
                uint held when held <= int.MaxValue => (int)held,
                long held when held is >= int.MinValue and <= int.MaxValue => (int)held,
                ulong held when held <= int.MaxValue => (int)held,
                _ => null,
            }
            : null;

    private static bool? Test(IOperation test, IOperation reduced, int value)
        => test switch {
            IIsPatternOperation matched => Numeric.Pattern(matched.Pattern, value, static operand => Small(operand)),
            IBinaryOperation { IsLifted: false, OperatorMethod: null } comparison
                when comparison.LeftOperand.Type?.SpecialType is SpecialType.System_Int32 or SpecialType.System_UInt32
                    or SpecialType.System_Int64 or SpecialType.System_UInt64 or SpecialType.System_IntPtr or SpecialType.System_UIntPtr
                => comparison.LeftOperand.Syntax.Span.Contains(reduced.Syntax.Span)
                    ? Numeric.Compare(comparison.OperatorKind, value, Small(comparison.RightOperand))
                    : Numeric.Compare(comparison.OperatorKind, Small(comparison.LeftOperand), value),
            _ => null,
        };

}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class WidenedProductRule() : CompilationStartAnalyzer(Descriptors.WidenedProduct) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RuntimeSymbols runtime = host.Table(static held => new RuntimeSymbols(held));
        ImmutableArray<ISymbol> sizes = host.Members("O:System.Runtime.CompilerServices.Unsafe.SizeOf");
        int Bits(ITypeSymbol? type)
            => type?.SpecialType switch {
                SpecialType.System_SByte => 7,
                SpecialType.System_Byte => 8,
                SpecialType.System_Int16 => 15,
                SpecialType.System_UInt16 or SpecialType.System_Char => 16,
                SpecialType.System_Int32 => 31,
                SpecialType.System_UInt32 => 32,
                SpecialType.System_Int64 or SpecialType.System_IntPtr => 63,
                SpecialType.System_UInt64 or SpecialType.System_UIntPtr => 64,
                _ when Among(type, runtime.Wide) => 127,
                _ => 0,
            };
        bool Scale(IOperation operand)
            => operand is ISizeOfOperation || (operand is IInvocationOperation call && Among(call.TargetMethod, sizes));
        bool Product(IOperation input, IOperation factor, int held)
            => !Scale(input) && !Scale(factor) && factor.ConstantValue switch {
                { HasValue: false } => Bits(input.Type) + Bits(factor.Type) > held,
                { Value: IConvertible signed and (sbyte or short or int or long) }
                    when signed.ToInt64(CultureInfo.InvariantCulture) is < 0 and var negative
                    => input.Type?.SpecialType is SpecialType.System_Byte or SpecialType.System_UInt16 or SpecialType.System_UInt32 or SpecialType.System_Char
                        ? ((BigInteger.One << Bits(input.Type)) - 1) * -new BigInteger(negative) > BigInteger.One << held
                        : (BigInteger.One << Bits(input.Type)) * -new BigInteger(negative) >= BigInteger.One << held,
                _ => false,
            };
        bool Overflows(IBinaryOperation formed)
            => (Stripped(formed.LeftOperand), Stripped(formed.RightOperand), Bits(formed.Type)) is var (left, right, held)
            && (formed.OperatorKind, Bits(left.Type)) switch {
                (BinaryOperatorKind.Multiply, _) => left.ConstantValue.HasValue ? Product(right, left, held) : Product(left, right, held),
                (BinaryOperatorKind.LeftShift, var bits)
                    => right.ConstantValue is { HasValue: true, Value: int amount } ? bits + (amount & (held <= 32 ? 31 : 63)) > held : bits > 0,
                _ => false,
            };
        return [new AnalyzerAction.Operation([OperationKind.Conversion], (found, analysis) => {
            if (found is IConversionOperation {
                    Type: { } target, SemanticModel: { } model,
                    Operand: IBinaryOperation { OperatorMethod: null, IsLifted: false, ConstantValue.HasValue: false, Type: { } narrow } formed,
                } widened
                && Bits(narrow) is > 0 and var held && Bits(target) > held + 1 && Overflows(formed) && !Quoted(widened, host))
                analysis.ReportDiagnostic(widened.Syntax
                    is CastExpressionSyntax { Type: var written, Expression: ParenthesizedExpressionSyntax { Expression: BinaryExpressionSyntax product } }
                    && product == formed.Syntax
                        ? Descriptors.WidenedProduct.With(
                            formed.Syntax.GetLocation(), model,
                            [Edits.Replace(widened.Syntax, $"({written}){product.Left} {product.OperatorToken} {product.Right}")],
                            analysis.CancellationToken, formed.Syntax, narrow.ToDisplayString(s_shown), target.ToDisplayString(s_shown))
                        : Diagnostic.Create(
                            Descriptors.WidenedProduct, formed.Syntax.GetLocation(), formed.Syntax, narrow.ToDisplayString(s_shown), target.ToDisplayString(s_shown)));
        })];
    }
}
