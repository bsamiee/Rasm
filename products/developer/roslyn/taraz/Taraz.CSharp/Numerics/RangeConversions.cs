using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp.Numerics;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class LateRangeTestRule() : CompilationStartAnalyzer(Descriptors.LateRangeTest) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        NumericTypes runtime = host.Table(static start => new NumericTypes(start));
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
                    && runtime.Integer(targetType) is not null && targetType.SpecialType is not SpecialType.System_Char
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
        NumericTypes integers = host.Table(static start => new NumericTypes(start));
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
                    && integers.Integer(target) is { } range
                    && (type switch {
                        INamedTypeSymbol { EnumUnderlyingType: not null } declared => declared.GetMembers().OfType<IFieldSymbol>()
                            .FirstOrDefault(member => member.ConstantValue is IConvertible constant && !range.Contains(NumericTypes.IntegerValue(constant)))?.Name,
                        { SpecialType: SpecialType.System_Enum } or ITypeParameterSymbol when IsAnyEnum(type) && IsExternallyVisible(analysis.ContainingSymbol)
                            && !ContainingBody(call).Descendants(static part => part is not (ILocalFunctionOperation or IAnonymousFunctionOperation)).OfType<IInvocationOperation>()
                                .Any(other => IsOneOf(other.TargetMethod, widths)) => range.Signed ? "ulong.MaxValue" : "-1",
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
