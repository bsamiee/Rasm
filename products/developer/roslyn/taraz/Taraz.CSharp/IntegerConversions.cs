using System.Collections.Immutable;
using System.Globalization;
using System.Numerics;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class WidenedProductRule() : CompilationStartAnalyzer(Descriptors.WidenedProduct) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RuntimeSymbols runtime = host.Table(static start => new RuntimeSymbols(start));
        ImmutableArray<ISymbol> sizes = host.Members("O:System.Runtime.CompilerServices.Unsafe.SizeOf");
        bool IsSize(IOperation operand) => operand is ISizeOfOperation || (operand is IInvocationOperation call && IsOneOf(call.TargetMethod, sizes));
        bool IsProductPast(int bits, IOperation operand, IOperation factor)
            => !IsSize(operand) && !IsSize(factor) && factor.ConstantValue switch {
                { HasValue: false } => runtime.IntegerBits(operand.Type) + runtime.IntegerBits(factor.Type) > bits,
                { Value: IConvertible number and not char } when new BigInteger(number.ToDecimal(CultureInfo.InvariantCulture)) is var scale
                    => ((BigInteger.One << runtime.IntegerBits(operand.Type)) - (Numeric.IsUnsigned(operand.Type) ? 1 : 0)) * BigInteger.Abs(scale)
                        > (BigInteger.One << bits) - (Numeric.IsUnsigned(operand.Type) == (scale.Sign < 0) ? 0 : 1),
                _ => false,
            };
        bool Overflows(IBinaryOperation result, int bits)
            => (SkipConversions(result.LeftOperand), SkipConversions(result.RightOperand)) is var (left, right) && runtime.IntegerBits(left.Type) is var operandBits
            && result.OperatorKind switch {
                BinaryOperatorKind.Multiply => left.ConstantValue.HasValue ? IsProductPast(bits, right, left) : IsProductPast(bits, left, right),
                BinaryOperatorKind.LeftShift => right.ConstantValue is { HasValue: true, Value: int count } ? operandBits + (count & ((bits - 1) | 31)) > bits : operandBits > 0,
                _ => false,
            };
        return [
            new AnalyzerAction.Operation([OperationKind.Conversion], (operation, analysis)
                => operation is IConversionOperation {
                    Type: { } target, SemanticModel: { } model,
                    Operand: IBinaryOperation { OperatorMethod: null, IsLifted: false, ConstantValue.HasValue: false, Type: { } narrow } result,
                }
                    && runtime.IntegerBits(narrow) is > 0 and var bits
                    && (target.SpecialType is SpecialType.System_Double or SpecialType.System_Decimal
                        ? result is { OperatorKind: BinaryOperatorKind.Multiply, LeftOperand.ConstantValue.HasValue: false, RightOperand.ConstantValue.HasValue: false }
                        : runtime.IntegerBits(target) > bits + 1)
                    && Overflows(result, bits) && !IsCapturedAsSyntax(operation, host)
                        ? [
                            Descriptors.WidenedProduct.With(
                                result.Syntax.GetLocation(), model,
                                operation.Syntax is CastExpressionSyntax { Type: var castType, Expression: ParenthesizedExpressionSyntax { Expression: BinaryExpressionSyntax binary } }
                                    && binary == result.Syntax
                                        ? [Edits.Replace(operation.Syntax, $"({castType}){binary.Left} {binary.OperatorToken} {binary.Right}")]
                                        : [],
                                analysis.CancellationToken, result.Syntax, narrow.ToDisplayString(s_displayFormat), target.ToDisplayString(s_displayFormat)),
                        ]
                        : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SaturatingConversionRule() : CompilationStartAnalyzer(Descriptors.SaturatingConversion) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RuntimeSymbols runtime = host.Table(static start => new RuntimeSymbols(start));
        INamedTypeSymbol? math = host.Type(typeof(Math));
        bool IsLimit(IOperation? bound, INamedTypeSymbol target, string name)
            => bound switch {
                IConversionOperation { IsImplicit: true, Operand: var operand } when runtime.IntegerBits(operand.Type) > 0 => IsLimit(operand, target, name),
                IMemberReferenceOperation { Member: var member } when IsSame(member.ContainingType, target) && string.Equals(member.Name, name, StringComparison.Ordinal) => true,
                { ConstantValue: { HasValue: true, Value: IConvertible number and not char } } when runtime.IntegerBits(bound.Type) > 0
                    => target.GetMembers(name) is [IFieldSymbol { ConstantValue: IConvertible limit }]
                        ? number.ToDecimal(CultureInfo.InvariantCulture) == limit.ToDecimal(CultureInfo.InvariantCulture)
                        : name is nameof(int.MinValue) && Numeric.IsUnsigned(target) && number.ToDecimal(CultureInfo.InvariantCulture) is 0m,
                _ => false,
            };

        IOperation? Input(IInvocationOperation call, INamedTypeSymbol target)
            => call.TargetMethod.Name switch {
                "Clamp" when IsLimit(Argument(call, 1), target, nameof(int.MinValue)) && IsLimit(Argument(call, 2), target, nameof(int.MaxValue)) => Argument(call, 0),
                nameof(Math.Min) when Numeric.IsUnsigned(call.Type) || IsSame(call.Type, runtime.UInt128)
                    => IsLimit(Argument(call, 1), target, nameof(int.MaxValue)) ? Argument(call, 0)
                        : IsLimit(Argument(call, 0), target, nameof(int.MaxValue)) ? Argument(call, 1) : null,
                _ => null,
            };
        return [
            new AnalyzerAction.Operation([OperationKind.Conversion], (operation, analysis)
                => operation is IConversionOperation {
                    Syntax: CastExpressionSyntax cast, Type: INamedTypeSymbol target, SemanticModel: { } model, IsImplicit: false,
                    Operand: IInvocationOperation { TargetMethod: { IsStatic: true, Name: "Clamp" or nameof(Math.Min) } method, Type: { } source } call,
                }
                    && runtime.IntegerBits(target) > 0 && runtime.IntegerBits(source) > 0 && !IsSame(target, source)
                    && (IsSame(method.ContainingType, math) || IsSame(method.ContainingType, source)) && host.Compilation.HasImplicitConversion(target, source)
                    && Input(call, target) is { } input && SymbolEqualityComparer.Default.Equals(SkipConversions(input).Type, source)
                    && GetMethods(target, "CreateSaturating") is [{ IsStatic: true, DeclaredAccessibility: Accessibility.Public, Arity: 1 } create]
                    && !IsCapturedAsSyntax(operation, host)
                        ? [Descriptors.SaturatingConversion.With(cast.GetLocation(), model, [Edits.Replace(cast, $"{target}.{create}({input})")],
                            analysis.CancellationToken, cast, $"{target.ToMinimalDisplayString(model, cast.SpanStart)}.{create.Name}({input.Syntax})")]
                        : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class LateRangeTestRule() : CompilationStartAnalyzer(Descriptors.LateRangeTest) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RuntimeSymbols runtime = host.Table(static start => new RuntimeSymbols(start));
        INamedTypeSymbol? exception = host.Type(typeof(Exception));
        ImmutableArray<ISymbol> roundings = [
            .. new[] { typeof(Math).FullName, "System.MathF", typeof(double).FullName, typeof(float).FullName, "System.Half", typeof(decimal).FullName }.SelectMany(owner => host.Members(
                $"O:{owner}.{nameof(Math.Round)}", $"O:{owner}.{nameof(Math.Floor)}", $"O:{owner}.{nameof(Math.Ceiling)}", $"O:{owner}.{nameof(Math.Truncate)}")),
        ];
        IOperation? RoundedOperand(IOperation definition) => definition is IInvocationOperation call && IsOneOf(call.TargetMethod, roundings) ? Receiver(call) : Numeric.ScaledOperand(definition);

        return [
            new AnalyzerAction.Operation([OperationKind.Conversion], (operation, analysis)
                => operation is IConversionOperation {
                    IsImplicit: false, ConstantValue.HasValue: false, Operand: { Type: { } sourceType } source, Type: { } targetType,
                } conversion
                    && runtime.IntegerBits(targetType) > 0 && targetType.SpecialType is not SpecialType.System_Char
                    && (conversion.OperatorMethod is null
                        ? conversion.IsChecked && sourceType.SpecialType is SpecialType.System_Double or SpecialType.System_Single
                        : sourceType.SpecialType is SpecialType.System_Decimal || (conversion.IsChecked && IsSame(sourceType, runtime.Half)))
                    && Usages(conversion) is { IsEmpty: false } reads && !reads.Any(IsWrite)
                    && reads.Select(RangeTest).FirstOrDefault(static test => test is not null) is { } test
                    && !IsCapturedAsSyntax(conversion, host) && FirstAncestor<ITryOperation>(conversion, static attempt => !attempt.Catches.IsEmpty) is null
                    && host.Flow(conversion, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && flow.ReachingDefinitions(source, RoundedOperand).OfType<IParameterReferenceOperation>().FirstOrDefault() is { Parameter: var parameter }
                    && source.DescendantsAndSelf().Select(Variable).OfType<ISymbol>().Append(parameter).ToImmutableArray() is var variables
                    && !variables.Any(variable => Numeric.IsValidated(conversion, variable, exception))
                    && !flow.Guarded(conversion, (condition, _) => condition.DescendantsAndSelf().Any(part => IsOneOf(Variable(part), variables)))
                        ? [Diagnostic.Create(Descriptors.LateRangeTest, conversion.Syntax.GetLocation(), conversion.Syntax, test.Syntax, parameter.Name)]
                        : []),
        ];
    }

    private static IOperation? RangeTest(IOperation read)
        => ExplicitParent(read) switch {
            IIsPatternOperation { Pattern: var pattern } test when pattern.DescendantsAndSelf().Where(Numeric.IsRelational).Skip(1).Any() => test,
            IBinaryOperation comparison when Numeric.IsRelational(comparison)
                && Iterate<IOperation>(comparison, static part => ExplicitParent(part) is IUnaryOperation { OperatorKind: UnaryOperatorKind.Not }
                    or IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.ConditionalOr } ? ExplicitParent(part) : null).Last() is var test
                && test.DescendantsAndSelf().OfType<IBinaryOperation>().Any(other => other != comparison && Numeric.IsRelational(other)
                    && (OperationShape.Equivalent(SkipConversions(other.LeftOperand), read) || OperationShape.Equivalent(SkipConversions(other.RightOperand), read))) => test,
            _ => null,
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class EnumRangeRule() : CompilationStartAnalyzer(Descriptors.EnumRange) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> conversions = [
            .. (host.Type(typeof(Convert))?.GetMembers() ?? []).OfType<IMethodSymbol>().Where(static method => method is {
                IsStatic: true, Parameters: [{ Type.SpecialType: SpecialType.System_Object }, ..],
                ReturnType.SpecialType: >= SpecialType.System_SByte and <= SpecialType.System_UInt64,
            }),
        ];
        ImmutableArray<ISymbol> widths = host.Members(
            $"O:{typeof(Enum).FullName}.{nameof(Enum.GetUnderlyingType)}", $"M:{typeof(Enum).FullName}.{nameof(Enum.GetTypeCode)}",
            $"M:{typeof(Type).FullName}.{nameof(Type.GetEnumUnderlyingType)}", $"O:{typeof(Type).FullName}.{nameof(Type.GetTypeCode)}",
            $"O:{typeof(Convert).FullName}.{nameof(Convert.GetTypeCode)}", "O:System.Runtime.CompilerServices.Unsafe.SizeOf");

        return [
            new AnalyzerAction.MemberReference(conversions, (operation, analysis)
                => operation is IInvocationOperation { Type: { } target } call && Argument(call, 0) is { } value && SkipConversions(value).Type is { } type
                    && target.GetMembers(nameof(int.MinValue)) is [IFieldSymbol { ConstantValue: IConvertible min }]
                    && target.GetMembers(nameof(int.MaxValue)) is [IFieldSymbol { ConstantValue: IConvertible max }]
                    && (type switch {
                        INamedTypeSymbol { EnumUnderlyingType: not null } declared => declared.GetMembers().OfType<IFieldSymbol>()
                            .FirstOrDefault(member => member.ConstantValue is IConvertible constant && constant.ToDecimal(CultureInfo.InvariantCulture) is var number
                                && (number < min.ToDecimal(CultureInfo.InvariantCulture) || number > max.ToDecimal(CultureInfo.InvariantCulture)))?.Name,
                        { SpecialType: SpecialType.System_Enum } or ITypeParameterSymbol when IsAnyEnum(type) && IsExternallyVisible(analysis.ContainingSymbol)
                            && !ContainingBody(call).Descendants(static part => part is not (ILocalFunctionOperation or IAnonymousFunctionOperation)).OfType<IInvocationOperation>()
                                .Any(other => IsOneOf(other.TargetMethod, widths)) => Numeric.IsUnsigned(target) ? "-1" : "ulong.MaxValue",
                        _ => null,
                    }) is { } outside
                    && !IsCapturedAsSyntax(call, host) && FirstAncestor<ITryOperation>(call, static attempt => !attempt.Catches.IsEmpty) is null
                        ? [Diagnostic.Create(Descriptors.EnumRange, call.Syntax.GetLocation(), call.Syntax, type.ToDisplayString(s_displayFormat), outside)]
                        : []),
        ];
    }

    private static bool IsAnyEnum(ITypeSymbol type)
        => type is { SpecialType: SpecialType.System_Enum }
        || (type is ITypeParameterSymbol { ConstraintTypes: var constraints } && constraints.Any(static constraint => constraint.SpecialType is SpecialType.System_Enum));
}
