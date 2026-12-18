using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;

namespace Taraz.CSharp.Thinktecture;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class EnumScanRule() : CompilationStartAnalyzer(Descriptors.EnumScan) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ThinktectureSymbols generated = host.Table(static start => new ThinktectureSymbols(start));
        KeyScans scans = new(host, generated, host.Table(static start => new LanguageExtSymbols(start)));
        return generated.Items.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference([.. scans.Required, .. scans.Membership, .. scans.Optional], (operation, analysis)
                => operation is IInvocationOperation call && !IsCapturedAsSyntax(call, host) && scans.Search(call) is (var source, var predicate)
                && scans.Items(source) is { Property.ContainingType: var owner } items
                && Lambda(predicate) is { Symbol.Parameters: [var item], Body: var body } && scans.Equality(SingleOperation(body)) is (var left, var right, var comparison)
                && (scans.IsKeyEquality(left, right, item, owner, comparison) ? right : scans.IsKeyEquality(right, left, item, owner, comparison) ? left : null) is { } key
                    ? [
                        Descriptors.EnumScan.With(
                            call.Syntax.GetLocation(), call.SemanticModel!, scans.Lookup(call, items, key), analysis.CancellationToken, call.TargetMethod.Name, owner.Name),
                    ]
                    : []),
        ];
    }

    // --- [TABLES]

    private sealed class KeyScans(CompilationStart host, ThinktectureSymbols generated, LanguageExtSymbols package) {
        private readonly ImmutableArray<IMethodSymbol> _filters = GetMethods(host.Type(typeof(Enumerable)), nameof(Enumerable.Where));
        private readonly ImmutableArray<IMethodSymbol> _sequences = GetMethods(package.Prelude, "toSeq");
        private readonly ImmutableArray<ISymbol> _stringEquals = host.Members(
            "M:System.String.Equals(System.String,System.StringComparison)", "M:System.String.Equals(System.String,System.String,System.StringComparison)");
        private readonly ImmutableArray<ISymbol> _defaultEquals = host.Members(
            "M:System.Object.Equals(System.Object)", "M:System.Object.Equals(System.Object,System.Object)", "M:System.IEquatable`1.Equals(`0)",
            "M:System.String.Equals(System.String,System.String)");
        private readonly ImmutableArray<ISymbol> _comparerEquals = host.Members("M:System.StringComparer.Equals(System.String,System.String)");
        private readonly ImmutableArray<ISymbol> _ordinalComparer = host.Members("P:System.StringComparer.Ordinal");
        private readonly ImmutableArray<ISymbol> _ordinalIgnoreCaseComparer = host.Members("P:System.StringComparer.OrdinalIgnoreCase");

        internal ImmutableArray<IMethodSymbol> Required { get; } = SearchMethods(host, nameof(Enumerable.First), nameof(Enumerable.Single));

        internal ImmutableArray<IMethodSymbol> Membership { get; } = [.. SearchMethods(host, nameof(Enumerable.Any)), .. package.Methods("Exists")];

        internal ImmutableArray<IMethodSymbol> Optional { get; } = [
            .. SearchMethods(host, nameof(Enumerable.FirstOrDefault), nameof(Enumerable.SingleOrDefault)), .. package.Methods("Find"),
        ];

        private static ImmutableArray<IMethodSymbol> SearchMethods(CompilationStart host, params ImmutableArray<string> names)
            => [.. GetMethods(host.Type(typeof(Enumerable)), names), .. GetMethods(host.Type(typeof(ImmutableArrayExtensions)), names)];

        // --- [SEARCHES]

        internal (IOperation Source, IOperation Predicate)? Search(IInvocationOperation call)
            => Receiver(call) is { } receiver && SkipConversions(receiver) is IInvocationOperation filter && IsOneOf(filter.TargetMethod, _filters)
                ? HasNoArguments(call) ? Operands(filter) : null
                : Operands(call);

        private static (IOperation Source, IOperation Predicate)? Operands(IInvocationOperation call)
            => Receiver(call) is { } source && call.Arguments.RemoveAll(argument => argument.Value == source) is [{ Value: var predicate }] ? (source, predicate) : null;

        internal IPropertyReferenceOperation? Items(IOperation source)
            => SkipConversions(source) switch {
                IInvocationOperation { TargetMethod: var method, Arguments: [{ Value: var input }] } when IsOneOf(method, _sequences) => Items(input),
                IPropertyReferenceOperation { Property: { IsStatic: true } property } items
                    when OverriddenOrImplementedMembers(property).Any(contract => IsOneOf(contract, generated.Items)) => items,
                _ => null,
            };

        internal ImmutableArray<Edit> Lookup(IInvocationOperation call, IPropertyReferenceOperation items, IOperation key)
            => (IsOneOf(call.TargetMethod, Required) ? generated.Gets : IsOneOf(call.TargetMethod, Membership) ? generated.TryGets : []) is var contracts
                && items.Property.ContainingType.GetMembers().OfType<IMethodSymbol>()
                    .FirstOrDefault(method => method.IsStatic && OverridesOrImplements(method, contract => IsOneOf(contract, contracts))) is { } lookup
                ? [
                    Edits.Replace(items.Syntax is MemberAccessExpressionSyntax { Name: var name } ? name : items.Syntax, $"{lookup}"),
                    lookup.Parameters.Length is 1
                        ? Edits.Replace(call.Syntax, $"{items.Syntax}({key})")
                        : Edits.Replace(call.Syntax, $"{items.Syntax}({key}, out _)"),
                ]
                : [];

        // --- [EQUALITY]

        internal (IOperation Left, IOperation Right, StringComparison Comparison)? Equality(IOperation? test)
            => test switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals, LeftOperand: var left, RightOperand: var right } => (left, right, StringComparison.Ordinal),
                IIsPatternOperation { Value: var value, Pattern: IConstantPatternOperation { Value: var constant } } => (value, constant, StringComparison.Ordinal),
                IInvocationOperation { TargetMethod: var method, Instance: var instance, Arguments: var arguments }
                    => arguments.OrderBy(static argument => argument.Parameter?.Ordinal).Select(static argument => argument.Value).Prepend(instance).OfType<IOperation>().ToImmutableArray() switch {
                        [var left, var right, { ConstantValue.Value: int comparison }] when IsOneOf(method, _stringEquals) => (left, right, (StringComparison)comparison),
                        [IPropertyReferenceOperation { Property: var comparer }, var left, var right] when IsOneOf(method, _comparerEquals) && IsOneOf(comparer, _ordinalComparer)
                            => (left, right, StringComparison.Ordinal),
                        [IPropertyReferenceOperation { Property: var comparer }, var left, var right]
                            when IsOneOf(method, _comparerEquals) && IsOneOf(comparer, _ordinalIgnoreCaseComparer) => (left, right, StringComparison.OrdinalIgnoreCase),
                        [var left, var right] when OverridesOrImplements(method, contract => IsOneOf(contract, _defaultEquals)) => (left, right, StringComparison.Ordinal),
                        _ => null,
                    },
                _ => null,
            };

        internal bool IsKeyEquality(IOperation read, IOperation value, IParameterSymbol item, INamedTypeSymbol owner, StringComparison comparison)
            => SkipConversions(read) is { Type: { } type } key && key switch {
                IMemberReferenceOperation { Instance: var instance, Member: var member } when generated.IsKeyMember(owner, member) => instance,
                IInvocationOperation { Instance: var instance, TargetMethod: var method } when IsOneOf(method, generated.KeyConversions)
                    && owner.FindImplementationForInterfaceMember(method) is { } implementation && generated.IsGenerated(implementation) => instance,
                _ => null,
            } is { } source
            && IsSame(Variable(SkipConversions(source is IConversionOperation { Conversion.IsReference: true, Operand: var operand } ? operand : source)), item)
            && SkipConversions(value) is var probe && SymbolEqualityComparer.Default.Equals(probe.Type, type) && !IsSame(Variable(probe), item)
            && probe is { ConstantValue.HasValue: true } or ILocalReferenceOperation { Local.RefKind: RefKind.None } or IParameterReferenceOperation { Parameter.RefKind: RefKind.None }
                or IFieldReferenceOperation { Field.IsReadOnly: true, Instance: null or IInstanceReferenceOperation }
            && (type.SpecialType, FindAttribute(owner, generated.KeyComparer)?.AttributeClass) switch {
                (SpecialType.System_String, null) => comparison is StringComparison.OrdinalIgnoreCase,
                (SpecialType.System_String, { TypeArguments: [var accessor, _] })
                    => (comparison is StringComparison.Ordinal && IsSame(accessor, generated.OrdinalAccessor))
                    || (comparison is StringComparison.OrdinalIgnoreCase && IsSame(accessor, generated.OrdinalIgnoreCaseAccessor)),
                ( >= SpecialType.System_Boolean and <= SpecialType.System_UInt64, null) => true,
                (_, null) => type.TypeKind is TypeKind.Enum,
                _ => false,
            };
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SpanKeyLookupRule() : CompilationStartAnalyzer(Descriptors.SpanKeyLookup) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ThinktectureSymbols generated = host.Table(static start => new ThinktectureSymbols(start));
        INamedTypeSymbol? readOnlySpan = host.Type("T:System.ReadOnlySpan`1");
        ImmutableArray<ISymbol> copies = host.Members("M:System.ReadOnlySpan`1.ToString", "M:System.Span`1.ToString");
        bool HasProvidedComparer(INamedTypeSymbol owner)
            => FindAttribute(owner, generated.KeyComparer) is not { } attribute
            || (attribute.AttributeClass is { TypeArguments: [{ ContainingType: var enclosing }, _] } && IsSame(enclosing, generated.Accessors));
        return [
            new AnalyzerAction.MemberReference([.. generated.Gets, .. generated.TryGets, .. generated.Validates], (operation, analysis) => operation is IInvocationOperation {
                    Syntax: InvocationExpressionSyntax syntax, SemanticModel: { } model, TargetMethod: { IsStatic: true, IsGenericMethod: false, ContainingType: var owner } method,
                } call
                && Argument(call, 0) is IInvocationOperation { Instance.Syntax: ExpressionSyntax span, TargetMethod: var conversion } copy && IsOneOf(conversion, copies)
                && generated.IsSmartEnum(owner) && generated.IsGenerated(method) && HasProvidedComparer(owner) && !IsCapturedAsSyntax(call, host)
                && model.GetSpeculativeSymbolInfo(syntax.SpanStart, syntax.ReplaceNode(copy.Syntax, span), SpeculativeBindingOption.BindAsExpression).Symbol
                    is IMethodSymbol { Parameters: [{ Type: var key }, ..] } overload
                && IsSame(key, readOnlySpan) && IsSame(overload.ContainingType, owner) && generated.IsGenerated(overload)
                && SymbolEqualityComparer.Default.Equals(method.ReturnType, overload.ReturnType) && method.Parameters.Length == overload.Parameters.Length
                && method.Parameters.Skip(1).Zip(overload.Parameters.Skip(1), static (before, after)
                    => before.RefKind == after.RefKind && SymbolEqualityComparer.Default.Equals(before.Type, after.Type)).All(static isSame => isSame)
                    ? [
                        Descriptors.SpanKeyLookup.With(copy.Syntax.GetLocation(), model, [
                            Edits.Replace(syntax, $"{syntax.Expression}{syntax.ArgumentList}") with { Rebound = [overload, .. overload.Parameters] },
                            Edits.Replace(copy.Syntax, $"{span}"),
                        ], analysis.CancellationToken, DisplayName(method)),
                    ]
                    : []),
        ];
    }
}
