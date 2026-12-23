using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp.Numerics;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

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
