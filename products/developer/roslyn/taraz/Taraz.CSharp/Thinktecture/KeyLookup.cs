using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;
using Taraz.CSharp.Semantics;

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
                && (!IsOneOf(call.TargetMethod, scans.Required) || scans.IsKnownKey(call, owner, key, analysis))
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
        private readonly INamedTypeSymbol? _scanFailure = host.Type(typeof(InvalidOperationException));
        private readonly INamedTypeSymbol? _lookupFailure = host.Type("T:Thinktecture.UnknownSmartEnumIdentifierException");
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
            => (IsOneOf(call.TargetMethod, Membership) ? generated.TryGets
                : IsOneOf(call.TargetMethod, Required) ? generated.Gets : []) is var contracts
                && items.Property.ContainingType.GetMembers().OfType<IMethodSymbol>()
                    .FirstOrDefault(method => method.IsStatic && generated.IsGenerated(method) && OverridesOrImplements(method, contract => IsOneOf(contract, contracts))) is { } lookup
                ? [
                    Edits.Replace(items.Syntax is MemberAccessExpressionSyntax { Name: var name } ? name : items.Syntax, $"{lookup}"),
                    lookup.Parameters.Length is 1
                        ? Edits.Replace(call.Syntax, $"{items.Syntax}({key})")
                        : Edits.Replace(call.Syntax, $"{items.Syntax}({key}, out _)"),
                ]
                : [];

        internal bool IsKnownKey(IInvocationOperation call, INamedTypeSymbol owner, IOperation key, OperationAnalysisContext analysis) {
            DataFlow flow = host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken);
            return !Catching(call).Any(clause => clause.ExceptionType is null || (clause.ExceptionType is INamedTypeSymbol caught
                && (InheritsFrom(_scanFailure, caught) || InheritsFrom(_lookupFailure, caught))))
                && flow.Guarded(call, (condition, outcome) => outcome && SkipConversions(condition) is IInvocationOperation test
                    && IsSame(test.TargetMethod.ContainingType, owner) && generated.IsGenerated(test.TargetMethod)
                    && OverridesOrImplements(test.TargetMethod, contract => IsOneOf(contract, generated.TryGets))
                    && Argument(test, 0) is { } checkedKey && SymbolEqualityComparer.Default.Equals(checkedKey.Type, key.Type)
                    && flow.SameOrigin(checkedKey, key, static property => property is { IsReadOnly: true, GetMethod: { } getter }
                        && IsNonVirtual(getter) && HasBackingField(property)));
        }

        // --- [EQUALITY]

        internal (IOperation Left, IOperation Right, StringComparison Comparison)? Equality(IOperation? test)
            => test switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals, OperatorMethod: var equality, LeftOperand: var left, RightOperand: var right }
                    when equality is null or { ContainingType.SpecialType: SpecialType.System_String or SpecialType.System_Decimal or SpecialType.System_IntPtr or SpecialType.System_UIntPtr }
                        || IsSame(equality.ContainingType, _guid) => (left, right, StringComparison.Ordinal),
                IIsPatternOperation { Value: var value, Pattern: IConstantPatternOperation { Value: var constant } } => (value, constant, StringComparison.Ordinal),
                IInvocationOperation equals when Receiver(equals) is { } left && Argument(equals, equals.Instance is null ? 1 : 0) is { } right
                    => equals.TargetMethod switch {
                        var method when IsOneOf(method, _stringEquals)
                            && Argument(equals, equals.Instance is null ? 2 : 1) is { ConstantValue.Value: int comparison } => (left, right, (StringComparison)comparison),
                        var method when left is IPropertyReferenceOperation { Property: var comparer } && Argument(equals, 1) is { } other
                            && OverridesOrImplements(method, contract => IsOneOf(contract, _comparerEquals))
                            && generated.StringComparisonFor(comparer) is { } comparison
                            => (right, other, comparison),
                        var method when OverridesOrImplements(method, contract => IsOneOf(contract, _defaultEquals)) => (left, right, StringComparison.Ordinal),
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
            && (probe.ConstantValue.HasValue || DeclaredOperations.ReadOnlyVariable(probe) is not null)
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
        INamedTypeSymbol? accessorContract = host.Type("T:Thinktecture.IEqualityComparerAccessor`1");
        bool SupportsAlternateLookup(INamedTypeSymbol owner, CancellationToken cancellation)
            => FindAttribute(owner, generated.KeyComparer) is not { } attribute
            || (attribute.AttributeClass is { TypeArguments: [INamedTypeSymbol accessor, _] }
                && (generated.StringComparisonFor(accessor) is not null
                    || (accessor.AllInterfaces.Where(contract => IsSame(contract, accessorContract)).SelectMany(static contract => contract.GetMembers())
                        .Select(accessor.FindImplementationForInterfaceMember).OfType<IPropertySymbol>().FirstOrDefault() is { } property
                    && (host.InitialValue(property, cancellation) ?? host.ReturnedValue(property, cancellation)) is { Type: { } comparer }
                    && comparer.AllInterfaces.Any(contract => IsSame(contract, alternateComparer)
                        && contract.TypeArguments is [INamedTypeSymbol { TypeArguments: [{ SpecialType: SpecialType.System_Char }] } spanType, { SpecialType: SpecialType.System_String }]
                        && IsSame(spanType, readOnlySpan)))));
        return [
            new AnalyzerAction.MemberReference(lookups, (operation, analysis) => operation is IInvocationOperation {
                    Syntax: InvocationExpressionSyntax syntax, SemanticModel: { } model,
                    TargetMethod: { IsStatic: true, IsGenericMethod: false, ContainingType: var owner, Parameters: [{ Type.SpecialType: SpecialType.System_String }, ..] } method,
                } call
                && Argument(call, 0) is IInvocationOperation {
                    Instance: { Syntax: ExpressionSyntax span, Type: INamedTypeSymbol { TypeArguments: [{ SpecialType: SpecialType.System_Char }] } },
                    TargetMethod: var conversion,
                } copy && IsOneOf(conversion, copies)
                && generated.IsSmartEnum(owner) && generated.IsGenerated(method) && SupportsAlternateLookup(owner, analysis.CancellationToken) && !IsCapturedAsSyntax(call, host)
                && model.GetSpeculativeSymbolInfo(syntax.SpanStart, syntax.ReplaceNode(copy.Syntax, span), SpeculativeBindingOption.BindAsExpression).Symbol
                    is IMethodSymbol { Parameters: [{ Type: INamedTypeSymbol { TypeArguments: [{ SpecialType: SpecialType.System_Char }] } key }, ..] } overload
                && IsSame(key, readOnlySpan) && IsSame(overload.ContainingType, owner) && generated.IsGenerated(overload)
                && method.RefKind == overload.RefKind && SymbolEqualityComparer.Default.Equals(method.ReturnType, overload.ReturnType)
                && overload.Parameters[0].RefKind == method.Parameters[0].RefKind
                && method.HasParameters(overload.Parameters.SetItem(0, method.Parameters[0]))
                    ? [
                        Descriptors.SpanKeyLookup.With(copy.Syntax.GetLocation(), model, [
                            Edits.Replace(syntax, $"{syntax}"),
                            .. DeclaredOperations.Retarget(call, overload),
                            Edits.Replace(copy.Syntax, $"{span}"),
                        ], analysis.CancellationToken, DisplayName(method)),
                    ]
                    : []),
        ];
    }
}
