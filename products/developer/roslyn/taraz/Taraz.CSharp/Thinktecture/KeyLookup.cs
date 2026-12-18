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
        ThinktectureSymbols generated = host.Table(static held => new ThinktectureSymbols(held));
        Scans scans = host.Table(static held => new Scans(held, held.Table(static package => new LanguageExtSymbols(package))));
        bool Listed(IPropertySymbol property) => property.IsStatic && OverriddenOrImplementedMembers(property).Any(contract => IsOneOf(contract, generated.Listings));
        IPropertyReferenceOperation? Items(IOperation source)
            => SkipConversions(source) switch {
                IPropertyReferenceOperation { Property: var property } listing when Listed(property) => listing,
                IInvocationOperation { TargetMethod: var method, Arguments: [{ Value: var input }] } when IsOneOf(method, scans.Sequences)
                    && SkipConversions(input) is IPropertyReferenceOperation { Property: var property } listing && Listed(property) => listing,
                _ => null,
            };
        bool ReadsKey(IOperation read, IParameterSymbol item, ITypeSymbol owner)
            => SkipConversions(read) switch {
                IMemberReferenceOperation { Instance: { } instance, Member: var member } => IsSame(Variable(SkipConversions(instance)), item) && generated.KeyMember(owner, member),
                IInvocationOperation { Instance: { } instance, TargetMethod: var method } when IsOneOf(method, generated.Keys)
                    && owner is INamedTypeSymbol named && named.FindImplementationForInterfaceMember(method) is IMethodSymbol implementation && generated.Emitted(implementation)
                    => IsSame(Variable(SkipConversions(instance is IConversionOperation { Conversion.IsReference: true, Operand: var operand } ? operand : instance)), item),
                _ => false,
            };
        bool Keyed(IOperation read, IOperation value, IParameterSymbol item, ITypeSymbol owner, StringComparison comparison)
            => SkipConversions(read).Type is { } type && ReadsKey(read, item, owner)
            && SkipConversions(value) is { } probe && SymbolEqualityComparer.Default.Equals(probe.Type, type)
            && (probe.ConstantValue.HasValue || (probe is ILocalReferenceOperation { Local.RefKind: RefKind.None }
                or IParameterReferenceOperation { Parameter.RefKind: RefKind.None }
                or IFieldReferenceOperation { Field.IsReadOnly: true, Instance: null or IInstanceReferenceOperation } && !IsSame(Variable(probe), item)))
            && (type.SpecialType, FindAttribute(owner, generated.KeyComparer)?.AttributeClass) switch {
                (SpecialType.System_String, null) => comparison is StringComparison.OrdinalIgnoreCase,
                (SpecialType.System_String, { TypeArguments: [var comparer, _] }) when IsSame(comparer, generated.OrdinalAccessor) => comparison is StringComparison.Ordinal,
                (SpecialType.System_String, { TypeArguments: [var comparer, _] }) when IsSame(comparer, generated.OrdinalIgnoreCaseAccessor)
                    => comparison is StringComparison.OrdinalIgnoreCase,
                (_, null) => type.TypeKind is TypeKind.Enum || type.SpecialType is SpecialType.System_Boolean or SpecialType.System_Char
                    or SpecialType.System_Byte or SpecialType.System_SByte or SpecialType.System_Int16 or SpecialType.System_UInt16
                    or SpecialType.System_Int32 or SpecialType.System_UInt32 or SpecialType.System_Int64 or SpecialType.System_UInt64,
                _ => false,
            };
        (IOperation Left, IOperation Right, StringComparison Comparison)? Compared(IOperation? body)
            => body is IInvocationOperation call
                ? (call, call.Arguments.Sort(static (first, second) => Nullable.Compare(first.Parameter?.Ordinal, second.Parameter?.Ordinal))) switch {
                    ( { Instance: { } read, TargetMethod: var method }, [var right, { Value.ConstantValue.Value: int kind }]) when IsOneOf(method, scans.StringEquals)
                        => (read, right.Value, (StringComparison)kind),
                    ( { Instance: null, TargetMethod: var method }, [var left, var right, { Value.ConstantValue.Value: int kind }]) when IsOneOf(method, scans.StringEquals)
                        => (left.Value, right.Value, (StringComparison)kind),
                    ( { Instance: IPropertyReferenceOperation { Property: var comparer }, TargetMethod: var method }, [var left, var right])
                        when IsOneOf(method, scans.ComparerEquals) && IsOneOf(comparer, scans.Ordinal) => (left.Value, right.Value, StringComparison.Ordinal),
                    ( { Instance: IPropertyReferenceOperation { Property: var comparer }, TargetMethod: var method }, [var left, var right])
                        when IsOneOf(method, scans.ComparerEquals) && IsOneOf(comparer, scans.OrdinalIgnoreCase) => (left.Value, right.Value, StringComparison.OrdinalIgnoreCase),
                    ( { Instance: { } read, TargetMethod: var method }, [var probe]) when OverridesOrImplements(method, held => IsOneOf(held, scans.OrdinaryEquals))
                        => (read, probe.Value, StringComparison.Ordinal),
                    ( { Instance: null, TargetMethod: var method }, [var left, var right]) when OverridesOrImplements(method, held => IsOneOf(held, scans.OrdinaryEquals))
                        => (left.Value, right.Value, StringComparison.Ordinal),
                    _ => null,
                }
                : body switch {
                    IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals, LeftOperand: var left, RightOperand: var right } => (left, right, StringComparison.Ordinal),
                    IIsPatternOperation { Value: var read, Pattern: IConstantPatternOperation { Value: var probe } } => (read, probe, StringComparison.Ordinal),
                    _ => null,
                };
        ImmutableArray<Edit> Lookup(IInvocationOperation call, IPropertyReferenceOperation listing, IOperation key)
            => (IsOneOf(call.TargetMethod, scans.Required), listing.Syntax, listing.Property.ContainingType) switch {
                (true, MemberAccessExpressionSyntax, var owner) when Scans.Lookup(owner, generated.Gets) is { } get => [Edits.Replace(call.Syntax, $"{owner}.{get}({key})")],
                (true, _, var owner) when Scans.Lookup(owner, generated.Gets) is { } get => [Edits.Replace(call.Syntax, $"{get}({key})")],
                (false, MemberAccessExpressionSyntax, var owner) when IsOneOf(call.TargetMethod, scans.Present) && Scans.Lookup(owner, generated.TryGets) is { } find
                    => [Edits.Replace(call.Syntax, $"{owner}.{find}({key}, out _)")],
                (false, _, var owner) when IsOneOf(call.TargetMethod, scans.Present) && Scans.Lookup(owner, generated.TryGets) is { } find
                    => [Edits.Replace(call.Syntax, $"{find}({key}, out _)")],
                _ => [],
            };
        return !generated.Present ? [] : [
            new AnalyzerAction.MemberReference([.. scans.Required, .. scans.Present, .. scans.Optional], (operation, analysis) => {
                if (operation is IInvocationOperation call && !IsCapturedAsSyntax(call, host) && Receiver(call) is { } receiver
                    && (SkipConversions(receiver) is IInvocationOperation { TargetMethod: var filter } filtered && IsOneOf(filter, scans.Filters)
                        ? HasNoArguments(call) && Receiver(filtered) is { } input ? (Source: input, Predicate: Predicate(filtered, input)) : default
                        : (Source: receiver, Predicate: Predicate(call, receiver))) is ({ } source, { } predicate)
                    && Items(source) is { } listing
                    && Lambda(predicate.Value) is { Symbol.Parameters: [var item] } function && Compared(SingleOperation(function.Body)) is (var left, var right, var comparison)
                    && (Keyed(left, right, item, listing.Property.ContainingType, comparison) ? right
                        : Keyed(right, left, item, listing.Property.ContainingType, comparison) ? left
                        : null) is { } key)
                    analysis.ReportDiagnostic(Descriptors.EnumScan.With(
                        call.Syntax.GetLocation(), call.SemanticModel!, Lookup(call, listing, key), analysis.CancellationToken,
                        call.TargetMethod.Name, listing.Property.ContainingType.Name));
            }),
        ];
    }

    private static IArgumentOperation? Predicate(IInvocationOperation call, IOperation source)
        => call.Arguments switch {
            [var only] when only.Value != source => only,
            [var first, var second] when first.Value == source => second,
            [var first, var second] when second.Value == source => first,
            _ => null,
        };

    // --- [TABLES]

    private sealed class Scans(CompilationStart host, LanguageExtSymbols package) {
        internal ImmutableArray<IMethodSymbol> Required { get; } = Searched(host, nameof(Enumerable.First), nameof(Enumerable.Single));

        internal ImmutableArray<IMethodSymbol> Present { get; } = [.. Searched(host, nameof(Enumerable.Any)), .. package.Methods("Exists")];

        internal ImmutableArray<IMethodSymbol> Optional { get; } = [.. Searched(host, nameof(Enumerable.FirstOrDefault), nameof(Enumerable.SingleOrDefault)),
            .. package.Methods("Find")];

        internal ImmutableArray<IMethodSymbol> Filters { get; } = GetMethods(host.Type(typeof(Enumerable)), nameof(Enumerable.Where));

        internal ImmutableArray<IMethodSymbol> Sequences { get; } = GetMethods(package.Prelude, "toSeq");

        internal ImmutableArray<ISymbol> StringEquals { get; } = host.Members(
            "M:System.String.Equals(System.String,System.StringComparison)", "M:System.String.Equals(System.String,System.String,System.StringComparison)");

        internal ImmutableArray<ISymbol> OrdinaryEquals { get; } = host.Members(
            "M:System.Object.Equals(System.Object)", "M:System.Object.Equals(System.Object,System.Object)", "M:System.IEquatable`1.Equals(`0)",
            "M:System.String.Equals(System.String,System.String)");

        internal ImmutableArray<ISymbol> ComparerEquals { get; } = host.Members("M:System.StringComparer.Equals(System.String,System.String)");

        internal ImmutableArray<ISymbol> Ordinal { get; } = host.Members("P:System.StringComparer.Ordinal");

        internal ImmutableArray<ISymbol> OrdinalIgnoreCase { get; } = host.Members("P:System.StringComparer.OrdinalIgnoreCase");

        internal static IMethodSymbol? Lookup(INamedTypeSymbol owner, ImmutableArray<ISymbol> contracts)
            => owner.GetMembers().OfType<IMethodSymbol>().FirstOrDefault(method => method.IsStatic && OverridesOrImplements(method, contract => IsOneOf(contract, contracts)));

        private static ImmutableArray<IMethodSymbol> Searched(CompilationStart host, params ImmutableArray<string> names)
            => [.. GetMethods(host.Type(typeof(Enumerable)), names), .. GetMethods(host.Type(typeof(ImmutableArrayExtensions)), names)];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SpanKeyLookupRule() : CompilationStartAnalyzer(Descriptors.SpanKeyLookup) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ThinktectureSymbols generated = host.Table(static held => new ThinktectureSymbols(held));
        Spans spans = host.Table(static held => new Spans(held));
        return [
            new AnalyzerAction.MemberReference([.. generated.Gets, .. generated.TryGets, .. generated.Validates], (operation, analysis) => {
                if (operation is IInvocationOperation {
                        Syntax: InvocationExpressionSyntax syntax, SemanticModel: { } model,
                        TargetMethod: { IsStatic: true, IsGenericMethod: false, ContainingType: var owner,
                            Parameters: [{ Type.SpecialType: SpecialType.System_String }, ..] } method,
                    } call
                    && Argument(call, 0) is IInvocationOperation {
                        Instance: { Syntax: ExpressionSyntax span, Type: INamedTypeSymbol { TypeArguments: [{ SpecialType: SpecialType.System_Char }] } },
                        TargetMethod: var materialize,
                    } copy
                    && IsOneOf(materialize, spans.Texts) && generated.SmartEnum(owner) && generated.Emitted(method) && spans.Shared(owner)
                    && model.GetSpeculativeSymbolInfo(syntax.SpanStart, syntax.ReplaceNode(copy.Syntax, span), SpeculativeBindingOption.BindAsExpression).Symbol is IMethodSymbol {
                        ContainingType: var target, Parameters: [{ Type: INamedTypeSymbol { TypeArguments: [{ SpecialType: SpecialType.System_Char }] } key }, ..],
                    } candidate
                    && IsSame(target, owner) && IsSame(key, spans.ReadOnlySpan) && generated.Emitted(candidate) && !IsCapturedAsSyntax(call, host)
                    && SymbolEqualityComparer.Default.Equals(method.ReturnType, candidate.ReturnType)
                    && method.Parameters.Length == candidate.Parameters.Length
                    && method.Parameters.Skip(1).Zip(candidate.Parameters.Skip(1), static (before, after) =>
                        before.RefKind == after.RefKind && SymbolEqualityComparer.Default.Equals(before.Type, after.Type)).All(static same => same))
                    analysis.ReportDiagnostic(Descriptors.SpanKeyLookup.With(copy.Syntax.GetLocation(), model, [
                        Edits.Replace(syntax, $"{syntax.Expression}{syntax.ArgumentList}") with { Rebound = [candidate, .. candidate.Parameters] },
                        Edits.Replace(copy.Syntax, $"{span}"),
                    ], analysis.CancellationToken, DisplayName(method)));
            }),
        ];
    }

    // --- [TABLES]

    private sealed class Spans(CompilationStart host) {
        private readonly ThinktectureSymbols _generated = host.Table(static held => new ThinktectureSymbols(held));

        internal INamedTypeSymbol? ReadOnlySpan { get; } = host.Type("T:System.ReadOnlySpan`1");

        internal ImmutableArray<ISymbol> Texts { get; } = host.Members("M:System.ReadOnlySpan`1.ToString", "M:System.Span`1.ToString");

        internal bool Shared(INamedTypeSymbol owner)
            => FindAttribute(owner, _generated.KeyComparer) switch {
                null => true,
                { AttributeClass.TypeArguments: [INamedTypeSymbol { ContainingType: var enclosing }, _] } => IsSame(enclosing, _generated.Accessors),
                _ => false,
            };
    }
}
