using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class ValueFactoryOverloadRule() : RuleSource(Descriptors.s_valueFactoryOverload) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
        => [new Rule.Symbol([SymbolKind.NamedType], static (symbol, analysis) => {
            foreach (Diagnostic finding in Overloads((INamedTypeSymbol)symbol)) analysis.ReportDiagnostic(finding);
        })];

    private static IEnumerable<Diagnostic> Overloads(INamedTypeSymbol owner)
        => from named in owner.GetMembers().OfType<IMethodSymbol>()
               .Where(static method => !method.IsImplicitlyDeclared && !method.IsOverride && method.ExplicitInterfaceImplementations.IsEmpty)
               .GroupBy(static method => method.Name, StringComparer.Ordinal)
           where named.Skip(1).Any()
           let set = named.Where(static method => !Contracted(method)).ToImmutableArray()
           where set.Length > 1
           from value in set
           from pair in (
               from held in value.Parameters
               from type in held is { RefKind: RefKind.None or RefKind.In, Type: ITypeParameterSymbol generic } ? [generic] : Enumerable.Empty<ITypeParameterSymbol>()
               where value.Parameters.Any(other => !SymbolEqualityComparer.Default.Equals(other, held) && Delegates(other, type))
               from factory in set
               where value.IsStatic == factory.IsStatic && value.Arity == factory.Arity && value.Parameters.Length == factory.Parameters.Length
                   && factory.Parameters[held.Ordinal] is {
                       RefKind: RefKind.None or RefKind.In,
                       Type: INamedTypeSymbol {
                           DelegateInvokeMethod: {
                               Parameters.IsEmpty: true, ReturnsByRef: false, ReturnsByRefReadonly: false,
                               ReturnType: ITypeParameterSymbol made,
                           },
                       },
                   }
                   && SameSlot(type, made) && held.RefKind == factory.Parameters[held.Ordinal].RefKind
                   && held.ScopedKind == factory.Parameters[held.Ordinal].ScopedKind && held.IsOptional == factory.Parameters[held.Ordinal].IsOptional
                   && held.Type.NullableAnnotation == made.NullableAnnotation
                   && factory.Parameters.Any(other => other.Ordinal != held.Ordinal && Delegates(other, made))
                   && value.RefKind == factory.RefKind
                   && Equivalent(value.ReturnType, factory.ReturnType)
                   && value.Parameters.Zip(factory.Parameters, (left, right) => left.Ordinal == held.Ordinal
                       || (left.RefKind == right.RefKind && left.ScopedKind == right.ScopedKind && left.IsParams == right.IsParams
                           && left.IsOptional == right.IsOptional && left.HasExplicitDefaultValue == right.HasExplicitDefaultValue
                           && (!left.HasExplicitDefaultValue || Equals(left.ExplicitDefaultValue, right.ExplicitDefaultValue))
                           && Equivalent(left.Type, right.Type))).All(static same => same)
               select (Held: held, Made: factory.Parameters[held.Ordinal], Factory: factory)).Take(1)
           select Diagnostic.Create(Descriptors.s_valueFactoryOverload, value.Locations[0], [pair.Factory.Locations[0]], Label(value), pair.Held.Name, pair.Made.Name);

    private static bool SameSlot(ITypeParameterSymbol left, ITypeParameterSymbol right)
        => SymbolEqualityComparer.Default.Equals(left, right)
        || (left.TypeParameterKind is TypeParameterKind.Method && right.TypeParameterKind is TypeParameterKind.Method && left.Ordinal == right.Ordinal);

    private static bool Equivalent(ITypeSymbol left, ITypeSymbol right)
        => left.NullableAnnotation == right.NullableAnnotation && (left, right) switch {
            (ITypeParameterSymbol first, ITypeParameterSymbol second) => SameSlot(first, second),
            (IArrayTypeSymbol first, IArrayTypeSymbol second) => first.Rank == second.Rank && Equivalent(first.ElementType, second.ElementType),
            (INamedTypeSymbol first, INamedTypeSymbol second) when Same(first, second)
                => (first.ContainingType is null || (second.ContainingType is { } owner && Equivalent(first.ContainingType, owner)))
                && first.TypeArguments.Zip(second.TypeArguments, Equivalent).All(static same => same),
            _ => SymbolEqualityComparer.IncludeNullability.Equals(left, right),
        };

    private static bool Delegates(IParameterSymbol parameter, ITypeParameterSymbol held)
        => parameter.Type is INamedTypeSymbol { DelegateInvokeMethod: { } invoke }
        && (Mentions(invoke.ReturnType, held) || invoke.Parameters.Any(argument => Mentions(argument.Type, held)));
}

public sealed class DefaultComparisonRule() : RuleSource(Descriptors.s_defaultComparison) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        Comparisons compared = host.Table(static held => new Comparisons(held));
        return [
            new Rule.Operation([OperationKind.Binary], (found, analysis) => {
                if (found is IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right }
                    && ((compared.Generic(Stripped(left).Type) && compared.Absent(right, analysis)) || (compared.Generic(Stripped(right).Type) && compared.Absent(left, analysis))))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_defaultComparison, found.Syntax.GetLocation(), found.Syntax));
            }),
            new Rule.Call(compared.Members, (found, analysis) => {
                if (found is IInvocationOperation call && compared.Generic(call) && call.Arguments.Any(argument => compared.Absent(argument.Value, analysis)))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_defaultComparison, call.Syntax.GetLocation(), call.Syntax));
            }),
        ];
    }

    private sealed class Comparisons(Host host) {
        private readonly ImmutableArray<INamedTypeSymbol> _numbers = [.. host.Members("T:System.Numerics.INumberBase`1").OfType<INamedTypeSymbol>()];

        internal ImmutableArray<ISymbol> Members { get; } = [
            .. Semantics.Members(host.Compilation.GetSpecialType(SpecialType.System_Object), nameof(Equals), nameof(ReferenceEquals)),
            .. Semantics.Members(host.Type(typeof(EqualityComparer<>)), nameof(EqualityComparer<>.Equals)),
            .. Semantics.Members(host.Type(typeof(Comparer<>)), nameof(Comparer<>.Compare)),
            .. Semantics.Members(host.Type(typeof(IEquatable<>)), nameof(IEquatable<>.Equals)),
            .. Semantics.Members(host.Type(typeof(IEqualityComparer<>)), nameof(IEqualityComparer<>.Equals)),
            .. Semantics.Members(host.Type(typeof(IComparer<>)), nameof(IComparer<>.Compare)),
        ];

        internal bool Generic(ITypeSymbol? type)
            => type is ITypeParameterSymbol { HasReferenceTypeConstraint: false } parameter
            && !parameter.ConstraintTypes.Any(constraint => Among(constraint, _numbers) || constraint.AllInterfaces.Any(contract => Among(contract, _numbers)));

        internal bool Generic(IInvocationOperation call)
            => (call.TargetMethod.ContainingType is { TypeArguments: [var element] } && Generic(element))
            || (call.Instance is { } instance && Generic(Stripped(instance).Type)) || call.Arguments.Any(argument => Generic(Stripped(argument.Value).Type));

        internal bool Absent(IOperation value, OperationAnalysisContext analysis)
            => host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken).Origins(value) is { IsEmpty: false } origins
            && origins.All(origin => origin is IDefaultValueOperation { Type: var type } && Generic(type));
    }
}

public sealed class FuncEquivalentDelegateRule() : RuleSource(Descriptors.s_funcEquivalentDelegate) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        Standard standard = host.Table(static held => new Standard(held));
        return [
            new Rule.Symbol([SymbolKind.NamedType], (symbol, analysis) => {
                if (symbol is INamedTypeSymbol { TypeKind: TypeKind.Delegate } type && standard.Restates(type))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_funcEquivalentDelegate, type.Locations.FirstOrDefault(), type.Name));
            }),
        ];
    }

    private sealed class Standard(Host host) {
        private readonly INamedTypeSymbol _root = host.Compilation.GetSpecialType(SpecialType.System_Object);

        private readonly INamedTypeSymbol? _arguments = host.Type(typeof(EventArgs));

        private readonly INamespaceSymbol _system = host.Compilation.GetSpecialType(SpecialType.System_Object).ContainingNamespace;

        internal bool Restates(INamedTypeSymbol type)
            => type.DelegateInvokeMethod is { ReturnsByRef: false, ReturnsByRefReadonly: false } invoke && Sourced(type) && type.GetAttributes().IsEmpty
            && type.TypeParameters.All(static parameter => !parameter.HasReferenceTypeConstraint && !parameter.HasValueTypeConstraint
                && !parameter.HasUnmanagedTypeConstraint && !parameter.HasNotNullConstraint && !parameter.HasConstructorConstraint && parameter.ConstraintTypes.IsEmpty)
            && invoke.GetReturnTypeAttributes().IsEmpty
            && invoke.Parameters.All(static parameter
                => parameter is { RefKind: RefKind.None, IsParams: false, IsOptional: false, HasExplicitDefaultValue: false, ScopedKind: ScopedKind.None }
                && parameter.GetAttributes().IsEmpty)
            && !(invoke is { ReturnsVoid: true, Parameters: [var sender, var payload] } && Same(sender.Type, _root) && _arguments is not null && Derives(payload.Type, _arguments))
            && _system.GetTypeMembers(invoke.ReturnsVoid ? nameof(Action) : nameof(Func<>), invoke.Parameters.Length + (invoke.ReturnsVoid ? 0 : 1)) is [var generic]
            && invoke.Parameters.Select(static parameter => parameter.Type).ToImmutableArray() is var inputs
            && (invoke.ReturnsVoid ? inputs : inputs.Add(invoke.ReturnType)).Zip(generic.TypeParameters, Supported).All(static supported => supported);

        private static bool Supported(ITypeSymbol type, ITypeParameterSymbol slot)
            => type is not (IPointerTypeSymbol or IFunctionPointerTypeSymbol or IErrorTypeSymbol)
            && type.SpecialType is not (SpecialType.System_TypedReference or SpecialType.System_ArgIterator or SpecialType.System_RuntimeArgumentHandle)
            && (slot.AllowsRefLikeType || (!type.IsRefLikeType && type is not ITypeParameterSymbol { AllowsRefLikeType: true }));
    }
}

public sealed class SameNameEnumMappingRule() : RuleSource(Descriptors.s_sameNameEnumMapping) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        Names names = host.Table(static held => new Names(held));
        return [
            new Rule.Operation([OperationKind.SwitchExpression], (found, analysis) => Report(names.Switched((ISwitchExpressionOperation)found, analysis), analysis)),
            new Rule.Call(names.Parses, (found, analysis) => Report(names.Parsed(found, analysis), analysis)),
            new Rule.Call(names.Listings, (found, analysis) => Report(names.Searched(found, analysis), analysis)),
        ];
    }

    private static void Report((IOperation Site, ITypeSymbol Source, ITypeSymbol Target)? mapped, OperationAnalysisContext analysis) {
        if (mapped is ( { } site, { } source, { } target) && !Same(source, target))
            analysis.ReportDiagnostic(Diagnostic.Create(
                Descriptors.s_sameNameEnumMapping, site.Syntax.GetLocation(), source.ToDisplayString(s_shown), target.ToDisplayString(s_shown)));
    }

    private sealed class Names(Host host) {
        private readonly ImmutableArray<IMethodSymbol> _searches = Members(host.Type(typeof(Enumerable)),
            nameof(Enumerable.First), nameof(Enumerable.FirstOrDefault), nameof(Enumerable.Single), nameof(Enumerable.SingleOrDefault),
            nameof(Enumerable.Last), nameof(Enumerable.LastOrDefault));

        private readonly ImmutableArray<IMethodSymbol> _names = Members(host.Compilation.GetSpecialType(SpecialType.System_Enum), nameof(Enum.GetName));

        private readonly ImmutableArray<IMethodSymbol> _printed = [
            .. Members(host.Compilation.GetSpecialType(SpecialType.System_Enum), nameof(ToString)),
            .. Members(host.Compilation.GetSpecialType(SpecialType.System_Object), nameof(ToString)),
        ];

        private readonly ImmutableArray<IMethodSymbol> _converted = Members(host.Type(typeof(Convert)), nameof(Convert.ToString));

        private readonly ImmutableArray<IMethodSymbol> _formats = Members(host.Compilation.GetSpecialType(SpecialType.System_String), nameof(string.Format));

        private readonly ImmutableArray<IMethodSymbol> _equalities = [
            .. Members(host.Compilation.GetSpecialType(SpecialType.System_String), nameof(Equals)),
            .. Members(host.Compilation.GetSpecialType(SpecialType.System_Object), nameof(Equals)),
        ];

        private readonly ImmutableArray<IMethodSymbol> _transforms = [
            .. Members(
                host.Compilation.GetSpecialType(SpecialType.System_String),
                nameof(string.ToUpperInvariant), nameof(string.ToLowerInvariant), nameof(string.ToUpper), nameof(string.ToLower), nameof(string.Trim)),
            .. Members(host.Type("T:System.MemoryExtensions"), "AsSpan", "AsMemory"),
        ];

        internal ImmutableArray<ISymbol> Parses { get; } = [.. Members(host.Compilation.GetSpecialType(SpecialType.System_Enum), nameof(Enum.Parse), nameof(Enum.TryParse))];

        internal ImmutableArray<ISymbol> Listings { get; } = [.. Members(host.Compilation.GetSpecialType(SpecialType.System_Enum), nameof(Enum.GetValues))];

        // --- [FORMS]

        internal (IOperation Site, ITypeSymbol Source, ITypeSymbol Target)? Switched(ISwitchExpressionOperation switched, OperationAnalysisContext analysis)
            => switched.Arms.Where(static arm => arm.Pattern is not IDiscardPatternOperation).ToImmutableArray() switch {
                { Length: < 2 } => null,
                var arms when arms.Select(Paired).ToImmutableArray() is [(var source, var target), ..] pairs
                    && pairs.All(pair => pair is ( { } read, { } written) && Same(read, switched.Value.Type) && Same(written, switched.Type)) => (switched, source, target),
                var arms when switched.Type is { TypeKind: TypeKind.Enum } target && arms.All(arm => Renamed(arm, target))
                    && Named(switched.Value, analysis) is { } source => (switched, source, target),
                _ => null,
            };

        internal (IOperation Site, ITypeSymbol Source, ITypeSymbol Target)? Parsed(IOperation found, OperationAnalysisContext analysis)
            => found is IInvocationOperation call && Listed(call) is { TypeKind: TypeKind.Enum } target
            && call.Arguments.Select(argument => Named(argument.Value, analysis)).OfType<ITypeSymbol>().FirstOrDefault() is { } source
                ? (call, source, target)
                : null;

        internal (IOperation Site, ITypeSymbol Source, ITypeSymbol Target)? Searched(IOperation found, OperationAnalysisContext analysis)
            => found is IInvocationOperation listed
            && Consumer(listed) switch {
                IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation search } => search,
                IInvocationOperation search when search.Instance == listed => search,
                _ => null,
            } is { Type: { TypeKind: TypeKind.Enum } target } searched
            && Same(Listed(listed), target) && Among(searched.TargetMethod, _searches)
            && searched.Arguments.Select(static argument => Lambda(argument.Value)).OfType<IAnonymousFunctionOperation>()
                .SelectMany(function => Equated(Sole(function.Body), analysis)).ToImmutableArray() is [var first, var second]
                ? Same(first, target) ? (searched, second, target) : Same(second, target) ? (searched, first, target) : null
                : null;

        // --- [NAMES]

        private ITypeSymbol? Named(IOperation value, OperationAnalysisContext analysis)
            => host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken).Origins(value, Moved)
                .Select(Member).Distinct<ITypeSymbol?>(SymbolEqualityComparer.Default).ToImmutableArray() is [{ } type]
                ? type
                : null;

        private IOperation? Moved(IOperation held)
            => Stripped(held) is IInvocationOperation call && Among(call.TargetMethod, _transforms) && Parameterless(call) ? Receiver(call) : null;

        private ITypeSymbol? Member(IOperation value)
            => Stripped(value) switch {
                INameOfOperation { Argument: IFieldReferenceOperation { Field.ContainingType: { TypeKind: TypeKind.Enum } owner } } => owner,
                IInvocationOperation call when Among(call.TargetMethod, _names) => Listed(call),
                IInvocationOperation { Instance: { } receiver } call when Among(call.TargetMethod, _printed) && Shown(call) => Enumerated(receiver),
                IInvocationOperation { Arguments: [var only] } call when Among(call.TargetMethod, _converted) => Enumerated(only.Value),
                IInvocationOperation { Arguments.Length: 2 } call when Among(call.TargetMethod, _formats)
                    && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 0)
                        is { Value.ConstantValue: { HasValue: true, Value: "{0}" or "{0:G}" or "{0:g}" or "{0:F}" or "{0:f}" } }
                    && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 1) is { } shown => Enumerated(shown.Value),
                IInterpolatedStringOperation {
                    Parts: [IInterpolationOperation { Expression: var shown, FormatString: null or { ConstantValue: { HasValue: true, Value: "G" or "g" or "F" or "f" } } }],
                } => Enumerated(shown),
                _ => null,
            };

        private ImmutableArray<ITypeSymbol> Equated(IOperation? body, OperationAnalysisContext analysis)
            => (body switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals, LeftOperand: var left, RightOperand: var right } => (Named(left, analysis), Named(right, analysis)),
                IInvocationOperation { Instance: { } left } call when Overridden(call.TargetMethod).Any(held => Among(held, _equalities)) && Argument(call, 0) is { } right
                    => (Named(left, analysis), Named(right, analysis)),
                IInvocationOperation { Instance: null } call when Among(call.TargetMethod, _equalities) && Argument(call, 0) is { } left && Argument(call, 1) is { } right
                    => (Named(left, analysis), Named(right, analysis)),
                _ => default,
            }) is ( { } first, { } second) ? [first, second] : [];

        private static (ITypeSymbol Source, ITypeSymbol Target)? Paired(ISwitchExpressionArmOperation arm)
            => arm is { Guard: null, Pattern: IConstantPatternOperation { Value: var tested } }
            && Stripped(tested) is IFieldReferenceOperation { Field: { ContainingType.TypeKind: TypeKind.Enum } read }
            && Stripped(arm.Value) is IFieldReferenceOperation { Field: { ContainingType.TypeKind: TypeKind.Enum } written }
            && string.Equals(read.Name, written.Name, StringComparison.Ordinal) && !Same(read.ContainingType, written.ContainingType)
                ? (read.ContainingType, written.ContainingType)
                : null;

        private static bool Renamed(ISwitchExpressionArmOperation arm, ITypeSymbol target)
            => arm is { Guard: null, Pattern: IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: string name } } }
            && Stripped(arm.Value) is IFieldReferenceOperation { Field: var field } && Same(field.ContainingType, target)
            && string.Equals(name, field.Name, StringComparison.Ordinal);

        private static bool Shown(IInvocationOperation call)
            => call.Arguments is [] || (call.Arguments is [var format] && format.Value.ConstantValue is { HasValue: true, Value: "G" or "g" or "F" or "f" });

        private static ITypeSymbol? Listed(IInvocationOperation call)
            => call.TargetMethod.TypeArguments.FirstOrDefault() ?? call.Arguments.Select(static argument => Enumerated(argument.Value)).OfType<ITypeSymbol>().FirstOrDefault();

        private static ITypeSymbol? Enumerated(IOperation value)
            => Stripped(value) switch { ITypeOfOperation typed => typed.TypeOperand, var held => held.Type } switch {
                { } type when type.TypeKind is TypeKind.Enum || type.SpecialType is SpecialType.System_Enum => type,
                _ => null,
            };
    }
}
