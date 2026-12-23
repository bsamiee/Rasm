using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp.Declarations;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SameNameEnumMappingRule() : CompilationStartAnalyzer(Descriptors.SameNameEnumMapping) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        EnumNames names = new(host);
        string advice = host.Type("T:Riok.Mapperly.Abstractions.MapEnumAttribute") is null
            ? "delete the same-named copy"
            : "delete the same-named copy, or map through `[MapEnum(EnumMappingStrategy.ByName)]` where both enums stay";
        IEnumerable<Diagnostic> Find((IOperation Site, ITypeSymbol Source, ITypeSymbol Target)? mapping)
            => mapping is ( { } site, { } source, { } target) && !IsSame(source, target)
                ? [
                    Diagnostic.Create(
                        Descriptors.SameNameEnumMapping, site.Syntax.GetLocation(), source.ToDisplayString(s_displayFormat), target.ToDisplayString(s_displayFormat), advice),
                ]
                : [];
        return [
            new AnalyzerAction.Operation([OperationKind.SwitchExpression], (choice, analysis) => Find(names.SwitchMapping((ISwitchExpressionOperation)choice, analysis))),
            new AnalyzerAction.MemberReference(names.Parses, (parse, analysis) => Find(names.ParseMapping(parse, analysis))),
            new AnalyzerAction.MemberReference(names.Listings, (listing, analysis) => Find(names.SearchMapping(listing, analysis))),
        ];
    }

    private sealed class EnumNames(CompilationStart host) {
        private readonly ImmutableArray<IMethodSymbol> _searches = GetMethods(host.Type(typeof(Enumerable)),
            nameof(Enumerable.First), nameof(Enumerable.FirstOrDefault), nameof(Enumerable.Single), nameof(Enumerable.SingleOrDefault),
            nameof(Enumerable.Last), nameof(Enumerable.LastOrDefault));

        private readonly ImmutableArray<IMethodSymbol> _getNames = GetMethods(host.Compilation.GetSpecialType(SpecialType.System_Enum), nameof(Enum.GetName));

        private readonly ImmutableArray<IMethodSymbol> _toStrings = [
            .. GetMethods(host.Compilation.GetSpecialType(SpecialType.System_Enum), nameof(ToString)),
            .. GetMethods(host.Compilation.GetSpecialType(SpecialType.System_Object), nameof(ToString)),
        ];

        private readonly ImmutableArray<IMethodSymbol> _conversions = GetMethods(host.Type(typeof(Convert)), nameof(Convert.ToString));

        private readonly ImmutableArray<IMethodSymbol> _formats = GetMethods(host.Compilation.GetSpecialType(SpecialType.System_String), nameof(string.Format));

        private readonly ImmutableArray<ISymbol> _equalities = [
            .. GetMethods(host.Compilation.GetSpecialType(SpecialType.System_String), nameof(Equals)),
            .. GetMethods(host.Compilation.GetSpecialType(SpecialType.System_Object), nameof(Equals)),
        ];

        private readonly ImmutableArray<IMethodSymbol> _transforms = [
            .. GetMethods(
                host.Compilation.GetSpecialType(SpecialType.System_String),
                nameof(string.ToUpperInvariant), nameof(string.ToLowerInvariant), nameof(string.ToUpper), nameof(string.ToLower), nameof(string.Trim)),
            .. GetMethods(host.Type(typeof(MemoryExtensions)), nameof(MemoryExtensions.AsSpan), nameof(MemoryExtensions.AsMemory)),
        ];

        internal ImmutableArray<ISymbol> Parses { get; } = [.. GetMethods(host.Compilation.GetSpecialType(SpecialType.System_Enum), nameof(Enum.Parse), nameof(Enum.TryParse))];

        internal ImmutableArray<ISymbol> Listings { get; } = [.. GetMethods(host.Compilation.GetSpecialType(SpecialType.System_Enum), nameof(Enum.GetValues))];

        // --- [MAPPINGS]

        internal (IOperation Site, ITypeSymbol Source, ITypeSymbol Target)? SwitchMapping(ISwitchExpressionOperation choice, OperationAnalysisContext analysis)
            => choice.Arms.Where(static arm => !(MatchesEverything(arm.Pattern, arm.Guard) && SkipConversions(arm.Value) is IThrowOperation))
                .ToImmutableArray() switch {
                    { Length: < 2 } => null,
                    var arms when arms.Select(SameNamePair).ToImmutableArray() is [(var source, var target), ..] pairs
                        && pairs.All(pair => pair is ( { } read, { } result) && IsSame(read, choice.Value.Type) && IsSame(result, choice.Type)) => (choice, source, target),
                    var arms when choice.Type is { TypeKind: TypeKind.Enum } target
                        && arms.All(arm => arm is { Guard: null, Pattern: IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: string name } } }
                            && SkipConversions(arm.Value) is IFieldReferenceOperation { Field: var field } && IsSame(field.ContainingType, target)
                            && string.Equals(name, field.Name, StringComparison.Ordinal))
                        && NamedEnum(choice.Value, analysis) is { } source => (choice, source, target),
                    _ => null,
                };

        internal (IOperation Site, ITypeSymbol Source, ITypeSymbol Target)? ParseMapping(IOperation operation, OperationAnalysisContext analysis)
            => operation is IInvocationOperation parse && EnumArgument(parse) is { TypeKind: TypeKind.Enum } target
            && parse.Arguments.Where(static argument => argument.Parameter is { RefKind: RefKind.None, Type: { SpecialType: SpecialType.System_String } or { IsRefLikeType: true } })
                .Select(argument => NamedEnum(argument.Value, analysis)).OfType<ITypeSymbol>().FirstOrDefault() is { } source
                ? (parse, source, target)
                : null;

        internal (IOperation Site, ITypeSymbol Source, ITypeSymbol Target)? SearchMapping(IOperation operation, OperationAnalysisContext analysis)
            => operation is IInvocationOperation listing
            && ExplicitParent(listing) switch {
                IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation call } => call,
                IInvocationOperation call when call.Instance == listing => call,
                _ => null,
            } is { Type: { TypeKind: TypeKind.Enum } target } search
            && IsSame(EnumArgument(listing), target) && IsOneOf(search.TargetMethod, _searches)
            && search.Arguments.Select(static argument => Lambda(argument.Value)).OfType<IAnonymousFunctionOperation>()
                .SelectMany(function => ComparedOperands(SingleOperation(function.Body))).Select(operand => NamedEnum(operand, analysis)).ToImmutableArray() is [{ } first, { } second]
                ? IsSame(first, target) ? (search, second, target) : IsSame(second, target) ? (search, first, target) : null
                : null;

        private ImmutableArray<IOperation> ComparedOperands(IOperation? body) => body is not null && DataFlow.Compared(body, _equalities) is (var left, var right, true) ? [left, right] : [];

        private static (ITypeSymbol Source, ITypeSymbol Target)? SameNamePair(ISwitchExpressionArmOperation arm)
            => arm is { Guard: null, Pattern: IConstantPatternOperation { Value: var constant } }
            && SkipConversions(constant) is IFieldReferenceOperation { Field: { ContainingType.TypeKind: TypeKind.Enum } source }
            && SkipConversions(arm.Value) is IFieldReferenceOperation { Field: { ContainingType.TypeKind: TypeKind.Enum } target }
            && string.Equals(source.Name, target.Name, StringComparison.Ordinal) && !IsSame(source.ContainingType, target.ContainingType)
                ? (source.ContainingType, target.ContainingType)
                : null;

        // --- [NAMES]

        private ITypeSymbol? NamedEnum(IOperation value, OperationAnalysisContext analysis)
            => EnumOfName(value) is { } direct ? direct
                : SkipConversions(value) is ILiteralOperation ? null
                : host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken)
                    .ReachingDefinitions(value, definition => SkipConversions(definition) is IInvocationOperation call && IsOneOf(call.TargetMethod, _transforms) && HasNoArguments(call)
                        ? Receiver(call) : null)
                    .Select(EnumOfName).Distinct<ITypeSymbol?>(SymbolEqualityComparer.Default).ToImmutableArray() is [{ } type]
                    ? type
                    : null;

        private ITypeSymbol? EnumOfName(IOperation value)
            => SkipConversions(value) switch {
                INameOfOperation { Argument: IFieldReferenceOperation { Field.ContainingType: { TypeKind: TypeKind.Enum } type } } => type,
                IInvocationOperation call when IsOneOf(call.TargetMethod, _getNames) => EnumArgument(call),
                IInvocationOperation { Instance: { } receiver, Arguments: [] or [{ Value.ConstantValue: { HasValue: true, Value: "G" or "g" or "F" or "f" } }] } call
                    when IsOneOf(call.TargetMethod, _toStrings) => EnumType(receiver),
                IInvocationOperation { Arguments.Length: 1 or 2 } call when IsOneOf(call.TargetMethod, _conversions) && Argument(call, 0) is { } argument => EnumType(argument),
                IInvocationOperation { Arguments.Length: 2 or 3 } call when IsOneOf(call.TargetMethod, _formats)
                    && (call.Arguments.Length is 2 ? (Argument(call, 0), Argument(call, 1))
                        : call.TargetMethod.Parameters is [{ Type.SpecialType: not SpecialType.System_String }, ..] ? (Argument(call, 1), Argument(call, 2)) : default)
                        is ( { ConstantValue: { HasValue: true, Value: "{0}" or "{0:G}" or "{0:g}" or "{0:F}" or "{0:f}" } }, { } argument)
                    => EnumType(argument),
                IInterpolatedStringOperation {
                    Parts: [IInterpolationOperation { Expression: var expression, FormatString: null or { ConstantValue: { HasValue: true, Value: "G" or "g" or "F" or "f" } } }],
                } => EnumType(expression),
                _ => null,
            };

        private static ITypeSymbol? EnumArgument(IInvocationOperation call)
            => call.TargetMethod.TypeArguments.FirstOrDefault() ?? call.Arguments.Select(static argument => EnumType(argument.Value)).OfType<ITypeSymbol>().FirstOrDefault();

        private static ITypeSymbol? EnumType(IOperation value)
            => SkipConversions(value) switch { ITypeOfOperation { TypeOperand: var type } => type, var operand => operand.Type } is { } candidate
                && (candidate.TypeKind is TypeKind.Enum || candidate.SpecialType is SpecialType.System_Enum) ? candidate : null;
    }
}
