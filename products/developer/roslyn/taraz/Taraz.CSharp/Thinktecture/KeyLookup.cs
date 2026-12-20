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
        if (generated.Items.IsEmpty) return [];

        KeyScans scans = new(host, generated, host.Table(static start => new LanguageExtSymbols(start)));
        return [
            new AnalyzerAction.MemberReference([.. scans.Required, .. scans.Membership, .. scans.Optional], (operation, analysis)
                => operation is IInvocationOperation { SemanticModel: { } model } call && !IsCapturedAsSyntax(call, host) && scans.Search(call) is (var source, var predicate)
                && scans.Items(source) is { Property.ContainingType: var owner } items
                && Lambda(predicate) is { Symbol.Parameters: [var item], Body: var body } && scans.Equality(SingleOperation(body)) is (var left, var right, var comparison)
                && (scans.IsKeyEquality(left, right, item, owner, comparison) ? right : scans.IsKeyEquality(right, left, item, owner, comparison) ? left : null) is { } key
                    ? [
                        Descriptors.EnumScan.With(
                            call.Syntax.GetLocation(), model, scans.Lookup(call, items, key), analysis.CancellationToken, call.TargetMethod.Name, owner.Name),
                    ]
                    : []),
        ];
    }

    // --- [TABLES]

    private sealed class KeyScans(CompilationStart host, ThinktectureSymbols generated, LanguageExtSymbols package) {
        private readonly INamedTypeSymbol? _guid = host.Type(typeof(Guid));
        private readonly ImmutableArray<IMethodSymbol> _filters = [
            .. GetMethods(host.Type(typeof(Enumerable)), nameof(Enumerable.Where)),
            .. GetMethods(host.Type(typeof(ImmutableArrayExtensions)), nameof(ImmutableArrayExtensions.Where)),
            .. GetMethods(package.Seq, "Filter", "Where"),
            .. GetMethods(host.Type("T:LanguageExt.MonoidKExtensions"), "Filter", "Where"),
        ];
        private readonly ImmutableArray<IMethodSymbol> _sequences = GetMethods(package.Prelude, "toSeq");
        private readonly ImmutableArray<ISymbol> _stringEquals = host.Members(
            "M:System.String.Equals(System.String,System.StringComparison)", "M:System.String.Equals(System.String,System.String,System.StringComparison)");
        private readonly ImmutableArray<ISymbol> _defaultEquals = host.Members(
            "M:System.Object.Equals(System.Object)", "M:System.Object.Equals(System.Object,System.Object)", "M:System.IEquatable`1.Equals(`0)",
            "M:System.String.Equals(System.String,System.String)");
        private readonly ImmutableArray<ISymbol> _comparerEquals = host.Members(
            "M:System.StringComparer.Equals(System.String,System.String)", "M:System.Collections.Generic.IEqualityComparer`1.Equals(`0,`0)");
        private readonly ImmutableArray<(ISymbol Property, StringComparison Comparison)> _comparers = [
            .. from row in new (string Id, StringComparison Comparison)[] {
                   ("P:System.StringComparer.Ordinal", StringComparison.Ordinal),
                   ("P:System.StringComparer.OrdinalIgnoreCase", StringComparison.OrdinalIgnoreCase),
                   ("P:System.StringComparer.CurrentCulture", StringComparison.CurrentCulture),
                   ("P:System.StringComparer.CurrentCultureIgnoreCase", StringComparison.CurrentCultureIgnoreCase),
                   ("P:System.StringComparer.InvariantCulture", StringComparison.InvariantCulture),
                   ("P:System.StringComparer.InvariantCultureIgnoreCase", StringComparison.InvariantCultureIgnoreCase),
                   ("P:System.Collections.Generic.EqualityComparer`1.Default", StringComparison.Ordinal),
               }
               from property in host.Members(row.Id)
               select (property, row.Comparison),
        ];

        internal ImmutableArray<IMethodSymbol> Required { get; } = SearchMethods(host, nameof(Enumerable.First), nameof(Enumerable.Single));

        internal ImmutableArray<IMethodSymbol> Membership { get; } = [
            .. SearchMethods(host, nameof(Enumerable.Any)), .. GetMethods(package.Seq, "Exists"), .. GetMethods(host.Type("T:LanguageExt.FoldableExtensions"), "Exists"),
        ];

        internal ImmutableArray<IMethodSymbol> Optional { get; } = [
            .. SearchMethods(host, nameof(Enumerable.FirstOrDefault), nameof(Enumerable.SingleOrDefault)),
            .. GetMethods(package.Seq, "Find"), .. GetMethods(host.Type("T:LanguageExt.FoldableExtensions"), "Find"),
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
                        [IPropertyReferenceOperation { Property: var comparer }, var left, var right]
                            when OverridesOrImplements(method, contract => IsOneOf(contract, _comparerEquals))
                                && _comparers.FirstOrDefault(row => IsSame(comparer, row.Property)) is { Property: not null, Comparison: var comparison }
                            => (left, right, comparison),
                        [var left, var right] when OverridesOrImplements(method, contract => IsOneOf(contract, _defaultEquals)) => (left, right, StringComparison.Ordinal),
                        _ => null,
                    },
                _ => null,
            };

        internal bool IsKeyEquality(IOperation read, IOperation value, IParameterSymbol item, INamedTypeSymbol owner, StringComparison comparison)
            => SkipConversions(read) is { Type: { } type } key && key switch {
                IMemberReferenceOperation { Instance: var instance, Member: var member } when generated.IsKeyMember(owner, member) => instance,
                IInvocationOperation { Instance: var instance, TargetMethod: var method }
                    when OverridesOrImplements(method, contract => IsOneOf(contract, generated.KeyConversions))
                        && (generated.IsGenerated(method) || (owner.FindImplementationForInterfaceMember(method) is { } implementation && generated.IsGenerated(implementation)))
                    => instance,
                _ => null,
            } is { } source
            && IsSame(Variable(SkipConversions(source is IConversionOperation { Conversion.IsReference: true, Operand: var operand } ? operand : source)), item)
            && SkipConversions(value) is var probe && SymbolEqualityComparer.Default.Equals(probe.Type, type) && !IsSame(Variable(probe), item)
            && probe is { ConstantValue.HasValue: true } or ILocalReferenceOperation { Local.RefKind: RefKind.None } or IParameterReferenceOperation { Parameter.RefKind: RefKind.None }
                or IFieldReferenceOperation { Field.IsReadOnly: true, Instance: null or IInstanceReferenceOperation }
            && (type.SpecialType, FindAttribute(owner, generated.KeyComparer)?.AttributeClass) switch {
                (SpecialType.System_String, null) => comparison is StringComparison.OrdinalIgnoreCase,
                (SpecialType.System_String, { TypeArguments: [var accessor, _] }) => generated.StringComparisonFor(accessor) == comparison,
                (_, null) => IsDefaultEquatableKey(type),
                (_, { TypeArguments: [var accessor, _] }) when IsSame(accessor, generated.DefaultAccessor) => IsDefaultEquatableKey(type),
                _ => false,
            };

        private bool IsDefaultEquatableKey(ITypeSymbol type)
            => type.TypeKind is TypeKind.Enum || IsSame(type, _guid)
            || type.SpecialType is (>= SpecialType.System_Boolean and <= SpecialType.System_UInt64)
                or SpecialType.System_Decimal or SpecialType.System_IntPtr or SpecialType.System_UIntPtr;
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SpanKeyLookupRule() : CompilationStartAnalyzer(Descriptors.SpanKeyLookup) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ThinktectureSymbols generated = host.Table(static start => new ThinktectureSymbols(start));
        ImmutableArray<ISymbol> lookups = [.. generated.Gets, .. generated.TryGets, .. generated.Validates];
        if (lookups.IsEmpty) return [];

        INamedTypeSymbol? readOnlySpan = host.Type("T:System.ReadOnlySpan`1");
        INamedTypeSymbol? alternateComparer = host.Type("T:System.Collections.Generic.IAlternateEqualityComparer`2");
        ImmutableArray<ISymbol> copies = host.Members("M:System.ReadOnlySpan`1.ToString", "M:System.Span`1.ToString");
        bool SupportsAlternateLookup(INamedTypeSymbol owner)
            => FindAttribute(owner, generated.KeyComparer) is not { } attribute
            || (attribute.AttributeClass is { TypeArguments: [var accessor, _] }
                && (IsSame(accessor.ContainingType, generated.Accessors)
                    || accessor.AllInterfaces.Any(contract => IsSame(contract, alternateComparer)
                        && contract.TypeArguments is [INamedTypeSymbol { TypeArguments: [{ SpecialType: SpecialType.System_Char }] } spanType, { SpecialType: SpecialType.System_String }]
                        && IsSame(spanType, readOnlySpan))));
        return [
            new AnalyzerAction.MemberReference(lookups, (operation, analysis) => operation is IInvocationOperation {
                    Syntax: InvocationExpressionSyntax syntax, SemanticModel: { } model,
                    TargetMethod: { IsStatic: true, IsGenericMethod: false, ContainingType: var owner, Parameters: [{ Type.SpecialType: SpecialType.System_String }, ..] } method,
                } call
                && Argument(call, 0) is IInvocationOperation {
                    Instance: { Syntax: ExpressionSyntax span, Type: INamedTypeSymbol { TypeArguments: [{ SpecialType: SpecialType.System_Char }] } },
                    TargetMethod: var conversion,
                } copy && IsOneOf(conversion, copies)
                && generated.IsSmartEnum(owner) && generated.IsGenerated(method) && SupportsAlternateLookup(owner) && !IsCapturedAsSyntax(call, host)
                && model.GetSpeculativeSymbolInfo(syntax.SpanStart, syntax.ReplaceNode(copy.Syntax, span), SpeculativeBindingOption.BindAsExpression).Symbol
                    is IMethodSymbol { Parameters: [{ Type: INamedTypeSymbol { TypeArguments: [{ SpecialType: SpecialType.System_Char }] } key }, ..] } overload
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
