using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Diagnostics.CodeAnalysis;
using System.Reflection;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DuplicateBodyRule() : CompilationStartAnalyzer(Descriptors.DuplicateBody) {

    // --- [MATCHING]

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        IMethodSymbol? current = GetMethods(host.Type(typeof(MethodBase)), nameof(MethodBase.GetCurrentMethod)).FirstOrDefault();
        IMethodSymbol? entry = host.Compilation.GetEntryPoint(token);
        return [new AnalyzerAction.SymbolStart(scope => {
            if (!((INamedTypeSymbol)scope.Symbol).GetMembers().OfType<IMethodSymbol>().Where(Candidate).Skip(1).Any()) return;

            ConcurrentBag<Body> bodies = [];
            scope.RegisterOperationBlockAction(block => {
                if (block.OwningSymbol is IMethodSymbol method && !IsSame(method, entry)
                    && IsSame(method.ContainingType, scope.Symbol) && Read(method, block.OperationBlocks, current) is { } body)
                    bodies.Add(body);
            });
            scope.RegisterSymbolEndAction(end => {
                foreach (Diagnostic copied in
                    from groupRows in bodies.OrderBy(static body => body.Method.Locations[0].SourceTree?.FilePath, StringComparer.Ordinal)
                        .ThenBy(static body => body.Method.Locations[0].SourceSpan.Start).GroupBy(static body => body)
                    let origin = groupRows.Key.Method
                    from copy in groupRows.Skip(1).Select(static body => body.Method)
                    where !string.Equals(copy.Name, origin.Name, StringComparison.Ordinal)
                    select Diagnostic.Create(Descriptors.DuplicateBody, copy.Locations[0], [origin.Locations[0]], copy.Name, origin.Name))
                    end.ReportDiagnostic(copied);
            });
        })];
    }

    private sealed record Body(IMethodSymbol Method, ImmutableArray<OperationShape> Steps) {
        private readonly int _hash = Steps.Aggregate((Method.IsStatic, Method.IsReadOnly, Method.Parameters.Length).GetHashCode(),
            static (hash, step) => (hash, step).GetHashCode());

        public override int GetHashCode() => _hash;

        public bool Equals([NotNullWhen(true)] Body? other)
            => other is not null && _hash == other._hash && Method.IsStatic == other.Method.IsStatic && Method.IsReadOnly == other.Method.IsReadOnly
            && Method.Parameters.Length == other.Method.Parameters.Length
            && SymbolEqualityComparer.IncludeNullability.Equals(Method.ReturnType, other.Method.ReturnType)
            && Method.ReturnNullableAnnotation == other.Method.ReturnNullableAnnotation
            && Method.Parameters.Zip(other.Method.Parameters, static (left, right) => left.NullableAnnotation == right.NullableAnnotation
                && SymbolEqualityComparer.IncludeNullability.Equals(left.Type, right.Type)).All(static same => same)
            && Steps.SequenceEqual(other.Steps);
    }

    // --- [BINDINGS]

    private static bool Candidate(IMethodSymbol method)
        => method is {
            MethodKind: MethodKind.Ordinary, DeclaredAccessibility: not Accessibility.Public,
            IsAsync: false, IsVirtual: false, IsOverride: false, IsPartialDefinition: false, PartialDefinitionPart: null, Arity: 0,
            ReturnsByRef: false, ReturnsByRefReadonly: false, ExplicitInterfaceImplementations.IsEmpty: true, IsImplicitlyDeclared: false,
        } && !ImplementsInterfaceMember(method);

    private static Body? Read(IMethodSymbol method, ImmutableArray<IOperation> blocks, IMethodSymbol? current)
        => Candidate(method)
        && method.GetAttributes().IsEmpty && method.GetReturnTypeAttributes().IsEmpty
        && method.Parameters.All(static parameter
            => parameter is { RefKind: RefKind.None, ScopedKind: ScopedKind.None, IsParams: false, IsOptional: false } && parameter.GetAttributes().IsEmpty)
        && blocks is [var held] && (held is IMethodBodyOperation body ? body.BlockBody ?? body.ExpressionBody : held as IBlockOperation) is { } root
        && root.DescendantsAndSelf().ToImmutableArray() is var operations
        && operations.Where(static step => step is IBinaryOperation or IUnaryOperation or IInvocationOperation or IObjectCreationOperation or IConditionalOperation
            or ISwitchExpressionOperation or IAssignmentOperation or IWithOperation or IInterpolationOperation).Skip(1).Any()
        && method.Parameters.Cast<ISymbol>().Concat(operations.SelectMany(static operation => operation switch {
            IAnonymousFunctionOperation function => function.Symbol.Parameters.Cast<ISymbol>(),
            IVariableDeclaratorOperation local => [local.Symbol],
            ILocalReferenceOperation { IsDeclaration: true, Local: var local } => [local],
            IDeclarationPatternOperation { DeclaredSymbol: { } local } => [local],
            IRecursivePatternOperation { DeclaredSymbol: { } local } => [local],
            IListPatternOperation { DeclaredSymbol: { } local } => [local],
            _ => [],
        })).Distinct(SymbolEqualityComparer.Default).Select(static (item, index) => (Item: item, Index: index))
            .ToImmutableDictionary(static pair => pair.Item, static pair => pair.Index, SymbolEqualityComparer.Default) is var bindings
        && operations.Select(operation => OperationShape.Of(operation, symbol => bindings.TryGetValue(symbol, out int ordinal) ? ordinal : null, current)).ToImmutableArray() is var steps
        && steps.All(static step => step.Kind is not OperationKind.None)
            ? new Body(method, steps)
            : null;
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ValueFactoryOverloadRule() : CompilationStartAnalyzer(Descriptors.ValueFactoryOverload) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [new AnalyzerAction.Symbol([SymbolKind.NamedType], static (symbol, analysis) => {
            foreach (Diagnostic finding in Overloads((INamedTypeSymbol)symbol)) analysis.ReportDiagnostic(finding);
        })];

    private static IEnumerable<Diagnostic> Overloads(INamedTypeSymbol owner)
        => from named in owner.GetMembers().OfType<IMethodSymbol>()
               .Where(static method => !method.IsImplicitlyDeclared && !method.IsOverride && method.ExplicitInterfaceImplementations.IsEmpty)
               .GroupBy(static method => method.Name, StringComparer.Ordinal)
           where named.Skip(1).Any()
           let set = named.Where(static method => !ImplementsInterfaceMember(method)).ToImmutableArray()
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
           select Diagnostic.Create(Descriptors.ValueFactoryOverload, value.Locations[0], [pair.Factory.Locations[0]], DisplayName(value), pair.Held.Name, pair.Made.Name);

    private static bool SameSlot(ITypeParameterSymbol left, ITypeParameterSymbol right)
        => SymbolEqualityComparer.Default.Equals(left, right)
        || (left.TypeParameterKind is TypeParameterKind.Method && right.TypeParameterKind is TypeParameterKind.Method && left.Ordinal == right.Ordinal);

    private static bool Equivalent(ITypeSymbol left, ITypeSymbol right)
        => left.NullableAnnotation == right.NullableAnnotation && (left, right) switch {
            (ITypeParameterSymbol first, ITypeParameterSymbol second) => SameSlot(first, second),
            (IArrayTypeSymbol first, IArrayTypeSymbol second) => first.Rank == second.Rank && Equivalent(first.ElementType, second.ElementType),
            (INamedTypeSymbol first, INamedTypeSymbol second) when IsSame(first, second)
                => (first.ContainingType is null || (second.ContainingType is { } owner && Equivalent(first.ContainingType, owner)))
                && first.TypeArguments.Zip(second.TypeArguments, Equivalent).All(static same => same),
            _ => SymbolEqualityComparer.IncludeNullability.Equals(left, right),
        };

    private static bool Delegates(IParameterSymbol parameter, ITypeParameterSymbol held)
        => parameter.Type is INamedTypeSymbol { DelegateInvokeMethod: { } invoke }
        && (ContainsTypeParameter(invoke.ReturnType, held) || invoke.Parameters.Any(argument => ContainsTypeParameter(argument.Type, held)));
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class FuncEquivalentDelegateRule() : CompilationStartAnalyzer(Descriptors.FuncEquivalentDelegate) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Standard standard = host.Table(static held => new Standard(held));
        INamedTypeSymbol? imported = host.Type("T:System.Runtime.InteropServices.LibraryImportAttribute");
        INamedTypeSymbol? generated = host.Type("T:System.Runtime.InteropServices.Marshalling.GeneratedComInterfaceAttribute");
        ConcurrentBag<INamedTypeSymbol> restated = [];
        ConcurrentBag<ITypeSymbol> marshaled = [];
        return [
            new AnalyzerAction.Symbol([SymbolKind.NamedType], (symbol, _) => {
                if (symbol is INamedTypeSymbol { TypeKind: TypeKind.Delegate } type && standard.Restates(type)) restated.Add(type);
            }),
            new AnalyzerAction.Symbol([SymbolKind.Method], (symbol, _) => {
                if (symbol is IMethodSymbol method && (method.IsExtern || method.ContainingType.IsComImport
                    || (FindAttribute(method, imported) ?? FindAttribute(method.ContainingType, generated)) is not null))
                    foreach (ITypeSymbol type in Passed(method)) marshaled.Add(type);
            }),
            new AnalyzerAction.CompilationEnd(() => new Unmarshaled(restated, marshaled, host.Members(
                "O:System.Runtime.InteropServices.Marshal.GetFunctionPointerForDelegate", "O:System.Runtime.InteropServices.Marshal.GetDelegateForFunctionPointer"))),
        ];
    }

    private static IEnumerable<ITypeSymbol> Passed(IMethodSymbol method) => method.Parameters.Select(static parameter => parameter.Type).Prepend(method.ReturnType);

    private sealed class Unmarshaled(ConcurrentBag<INamedTypeSymbol> restated, ConcurrentBag<ITypeSymbol> marshaled, ImmutableArray<ISymbol> pointers) : CompilationAnalyzer {
        internal override ImmutableArray<OperationKind> Kinds => [OperationKind.Invocation];

        internal override void Analyze(IOperation found, OperationAnalysisContext analysis) {
            if (found is IInvocationOperation call && IsOneOf(call.TargetMethod, pointers))
                foreach (ITypeSymbol type in call.TargetMethod.TypeArguments
                    .Concat(call.Arguments
                        .Select(static argument => SkipConversions(argument.Value) is ITypeOfOperation named ? named.TypeOperand : SkipConversions(argument.Value).Type).OfType<ITypeSymbol>()))
                    marshaled.Add(type);
        }

        internal override void End(CompilationAnalysisContext end) {
            ImmutableHashSet<ISymbol> native = [with(DeclarationComparer.s_shared), .. TraverseBreadthFirst<ITypeSymbol>(marshaled, Held, SymbolEqualityComparer.Default)];
            foreach (INamedTypeSymbol type in restated.Where(type => !native.Contains(type)))
                end.ReportDiagnostic(Diagnostic.Create(Descriptors.FuncEquivalentDelegate, type.Locations.FirstOrDefault(), type.Name));
        }

        private static IEnumerable<ITypeSymbol> Held(ITypeSymbol type)
            => type switch {
                IArrayTypeSymbol array => [array.ElementType],
                IPointerTypeSymbol pointer => [pointer.PointedAtType],
                INamedTypeSymbol { DelegateInvokeMethod: { } invoke } => Passed(invoke),
                INamedTypeSymbol when IsInSource(type) => type.GetMembers().OfType<IFieldSymbol>().Where(static field => !field.IsStatic).Select(static field => field.Type),
                _ => [],
            };
    }

    private sealed class Standard(CompilationStart host) {
        private readonly INamedTypeSymbol _root = host.Compilation.GetSpecialType(SpecialType.System_Object);

        private readonly INamedTypeSymbol? _arguments = host.Type(typeof(EventArgs));

        private readonly INamespaceSymbol _system = host.Compilation.GetSpecialType(SpecialType.System_Object).ContainingNamespace;

        internal bool Restates(INamedTypeSymbol type)
            => type.DelegateInvokeMethod is { ReturnsByRef: false, ReturnsByRefReadonly: false } invoke && IsInSource(type) && type.GetAttributes().IsEmpty
            && type.TypeParameters.All(static parameter => !parameter.HasReferenceTypeConstraint && !parameter.HasValueTypeConstraint
                && !parameter.HasUnmanagedTypeConstraint && !parameter.HasNotNullConstraint && !parameter.HasConstructorConstraint && parameter.ConstraintTypes.IsEmpty)
            && invoke.GetReturnTypeAttributes().IsEmpty
            && invoke.Parameters.All(static parameter
                => parameter is { RefKind: RefKind.None, IsParams: false, IsOptional: false, HasExplicitDefaultValue: false, ScopedKind: ScopedKind.None }
                && parameter.GetAttributes().IsEmpty)
            && !(invoke is { ReturnsVoid: true, Parameters: [var sender, var payload] } && IsSame(sender.Type, _root) && _arguments is not null && InheritsFrom(payload.Type, _arguments))
            && _system.GetTypeMembers(invoke.ReturnsVoid ? nameof(Action) : nameof(Func<>), invoke.Parameters.Length + (invoke.ReturnsVoid ? 0 : 1)) is [var generic]
            && invoke.Parameters.Select(static parameter => parameter.Type).ToImmutableArray() is var inputs
            && (invoke.ReturnsVoid ? inputs : inputs.Add(invoke.ReturnType)).Zip(generic.TypeParameters, Supported).All(static supported => supported);

        private static bool Supported(ITypeSymbol type, ITypeParameterSymbol slot)
            => type is not (IPointerTypeSymbol or IFunctionPointerTypeSymbol or IErrorTypeSymbol)
            && type.SpecialType is not (SpecialType.System_TypedReference or SpecialType.System_ArgIterator or SpecialType.System_RuntimeArgumentHandle)
            && (slot.AllowsRefLikeType || (!type.IsRefLikeType && type is not ITypeParameterSymbol { AllowsRefLikeType: true }));
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SameNameEnumMappingRule() : CompilationStartAnalyzer(Descriptors.SameNameEnumMapping) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Names names = host.Table(static held => new Names(held));
        string advice = host.Type("T:Riok.Mapperly.Abstractions.MapEnumAttribute") is null
            ? "delete the same-named copy"
            : "delete the same-named copy, or map through `[MapEnum(EnumMappingStrategy.ByName)]` where both enums stay";
        return [
            new AnalyzerAction.Operation([OperationKind.SwitchExpression], (found, analysis)
                => Report(names.Switched((ISwitchExpressionOperation)found, analysis), advice, analysis)),
            new AnalyzerAction.MemberReference(names.Parses, (found, analysis) => Report(names.Parsed(found, analysis), advice, analysis)),
            new AnalyzerAction.MemberReference(names.Listings, (found, analysis) => Report(names.Searched(found, analysis), advice, analysis)),
        ];
    }

    private static void Report((IOperation Site, ITypeSymbol Source, ITypeSymbol Target)? mapped, string advice, OperationAnalysisContext analysis) {
        if (mapped is ( { } site, { } source, { } target) && !IsSame(source, target))
            analysis.ReportDiagnostic(Diagnostic.Create(
                Descriptors.SameNameEnumMapping, site.Syntax.GetLocation(), source.ToDisplayString(s_displayFormat), target.ToDisplayString(s_displayFormat), advice));
    }

    private sealed class Names(CompilationStart host) {
        private readonly ImmutableArray<IMethodSymbol> _searches = GetMethods(host.Type(typeof(Enumerable)),
            nameof(Enumerable.First), nameof(Enumerable.FirstOrDefault), nameof(Enumerable.Single), nameof(Enumerable.SingleOrDefault),
            nameof(Enumerable.Last), nameof(Enumerable.LastOrDefault));

        private readonly ImmutableArray<IMethodSymbol> _names = GetMethods(host.Compilation.GetSpecialType(SpecialType.System_Enum), nameof(Enum.GetName));

        private readonly ImmutableArray<IMethodSymbol> _printed = [
            .. GetMethods(host.Compilation.GetSpecialType(SpecialType.System_Enum), nameof(ToString)),
            .. GetMethods(host.Compilation.GetSpecialType(SpecialType.System_Object), nameof(ToString)),
        ];

        private readonly ImmutableArray<IMethodSymbol> _converted = GetMethods(host.Type(typeof(Convert)), nameof(Convert.ToString));

        private readonly ImmutableArray<IMethodSymbol> _formats = GetMethods(host.Compilation.GetSpecialType(SpecialType.System_String), nameof(string.Format));

        private readonly ImmutableArray<IMethodSymbol> _equalities = [
            .. GetMethods(host.Compilation.GetSpecialType(SpecialType.System_String), nameof(Equals)),
            .. GetMethods(host.Compilation.GetSpecialType(SpecialType.System_Object), nameof(Equals)),
        ];

        private readonly ImmutableArray<IMethodSymbol> _transforms = [
            .. GetMethods(
                host.Compilation.GetSpecialType(SpecialType.System_String),
                nameof(string.ToUpperInvariant), nameof(string.ToLowerInvariant), nameof(string.ToUpper), nameof(string.ToLower), nameof(string.Trim)),
            .. GetMethods(host.Type("T:System.MemoryExtensions"), "AsSpan", "AsMemory"),
        ];

        internal ImmutableArray<ISymbol> Parses { get; } = [.. GetMethods(host.Compilation.GetSpecialType(SpecialType.System_Enum), nameof(Enum.Parse), nameof(Enum.TryParse))];

        internal ImmutableArray<ISymbol> Listings { get; } = [.. GetMethods(host.Compilation.GetSpecialType(SpecialType.System_Enum), nameof(Enum.GetValues))];

        // --- [FORMS]

        internal (IOperation Site, ITypeSymbol Source, ITypeSymbol Target)? Switched(ISwitchExpressionOperation switched, OperationAnalysisContext analysis)
            => switched.Arms.Where(static arm => !(arm is { Guard: null, Pattern: IDiscardPatternOperation, Value: var fallback } && SkipConversions(fallback) is IThrowOperation))
                .ToImmutableArray() switch {
                { Length: < 2 } => null,
                    var arms when arms.Select(Paired).ToImmutableArray() is [(var source, var target), ..] pairs
                        && pairs.All(pair => pair is ( { } read, { } written) && IsSame(read, switched.Value.Type) && IsSame(written, switched.Type)) => (switched, source, target),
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
            && ExplicitParent(listed) switch {
                IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation search } => search,
                IInvocationOperation search when search.Instance == listed => search,
                _ => null,
            } is { Type: { TypeKind: TypeKind.Enum } target } searched
            && IsSame(Listed(listed), target) && IsOneOf(searched.TargetMethod, _searches)
            && searched.Arguments.Select(static argument => Lambda(argument.Value)).OfType<IAnonymousFunctionOperation>()
                .SelectMany(function => Equated(SingleOperation(function.Body), analysis)).ToImmutableArray() is [var first, var second]
                ? IsSame(first, target) ? (searched, second, target) : IsSame(second, target) ? (searched, first, target) : null
                : null;

        // --- [NAMES]

        private ITypeSymbol? Named(IOperation value, OperationAnalysisContext analysis)
            => host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(value, Moved)
                .Select(Member).Distinct<ITypeSymbol?>(SymbolEqualityComparer.Default).ToImmutableArray() is [{ } type]
                ? type
                : null;

        private IOperation? Moved(IOperation held) => SkipConversions(held) is IInvocationOperation call && IsOneOf(call.TargetMethod, _transforms) && HasNoArguments(call) ? Receiver(call) : null;

        private ITypeSymbol? Member(IOperation value)
            => SkipConversions(value) switch {
                INameOfOperation { Argument: IFieldReferenceOperation { Field.ContainingType: { TypeKind: TypeKind.Enum } owner } } => owner,
                IInvocationOperation call when IsOneOf(call.TargetMethod, _names) => Listed(call),
                IInvocationOperation { Instance: { } receiver } call when IsOneOf(call.TargetMethod, _printed) && Shown(call) => Enumerated(receiver),
                IInvocationOperation { Arguments: [var only] } call when IsOneOf(call.TargetMethod, _converted) => Enumerated(only.Value),
                IInvocationOperation { Arguments.Length: 2 } call when IsOneOf(call.TargetMethod, _formats)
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
                IInvocationOperation { Instance: { } left } call when OverriddenMembersAndSelf(call.TargetMethod).Any(held => IsOneOf(held, _equalities)) && Argument(call, 0) is { } right
                    => (Named(left, analysis), Named(right, analysis)),
                IInvocationOperation { Instance: null } call when IsOneOf(call.TargetMethod, _equalities) && Argument(call, 0) is { } left && Argument(call, 1) is { } right
                    => (Named(left, analysis), Named(right, analysis)),
                _ => default,
            }) is ( { } first, { } second) ? [first, second] : [];

        private static (ITypeSymbol Source, ITypeSymbol Target)? Paired(ISwitchExpressionArmOperation arm)
            => arm is { Guard: null, Pattern: IConstantPatternOperation { Value: var tested } }
            && SkipConversions(tested) is IFieldReferenceOperation { Field: { ContainingType.TypeKind: TypeKind.Enum } read }
            && SkipConversions(arm.Value) is IFieldReferenceOperation { Field: { ContainingType.TypeKind: TypeKind.Enum } written }
            && string.Equals(read.Name, written.Name, StringComparison.Ordinal) && !IsSame(read.ContainingType, written.ContainingType)
                ? (read.ContainingType, written.ContainingType)
                : null;

        private static bool Renamed(ISwitchExpressionArmOperation arm, ITypeSymbol target)
            => arm is { Guard: null, Pattern: IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: string name } } }
            && SkipConversions(arm.Value) is IFieldReferenceOperation { Field: var field } && IsSame(field.ContainingType, target)
            && string.Equals(name, field.Name, StringComparison.Ordinal);

        private static bool Shown(IInvocationOperation call)
            => call.Arguments is [] || (call.Arguments is [var format] && format.Value.ConstantValue is { HasValue: true, Value: "G" or "g" or "F" or "f" });

        private static ITypeSymbol? Listed(IInvocationOperation call)
            => call.TargetMethod.TypeArguments.FirstOrDefault() ?? call.Arguments.Select(static argument => Enumerated(argument.Value)).OfType<ITypeSymbol>().FirstOrDefault();

        private static ITypeSymbol? Enumerated(IOperation value)
            => SkipConversions(value) switch { ITypeOfOperation typed => typed.TypeOperand, var held => held.Type } switch {
                { } type when type.TypeKind is TypeKind.Enum || type.SpecialType is SpecialType.System_Enum => type,
                _ => null,
            };
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ShadowedNameRule() : CompilationStartAnalyzer(Descriptors.ShadowedName) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ConcurrentDictionary<SyntaxTree, ImmutableHashSet<string>> local = new();
        ConcurrentDictionary<string, bool> shared = new(StringComparer.Ordinal);
        bool Declares(SyntaxTree tree, string name, CancellationToken cancellation)
            => local.GetOrAdd(tree, source => [
                    with(StringComparer.Ordinal),
                    .. source.GetRoot(cancellation).DescendantTokens()
                        .Where(static mark => mark.IsKind(SyntaxKind.IdentifierToken) && mark.Parent is not SimpleNameSyntax).Select(static mark => mark.ValueText),
                ]).Contains(name)
            || shared.GetOrAdd(name, held => host.Compilation.ContainsSymbolsWithName(held, SymbolFilter.TypeAndMember, cancellation));

        return [
            new AnalyzerAction.SyntaxNode([SyntaxKind.QualifiedName, SyntaxKind.SimpleMemberAccessExpression, SyntaxKind.AliasQualifiedName], (node, analysis) => {
                if (node is ExpressionSyntax use && Written(use) is (var left, { } right) && Declares(use.SyntaxTree, right.Identifier.ValueText, analysis.CancellationToken)
                    && !use.AncestorsAndSelf().Any(static held
                        => held is UsingDirectiveSyntax || (held.Parent is BaseNamespaceDeclarationSyntax space && space.Name == held))
                    && Hidden(use, left, right, analysis.SemanticModel, analysis.CancellationToken) is { } hider)
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.ShadowedName, use.GetLocation(), use, hider.ToDisplayString(SymbolDisplayFormat.MinimallyQualifiedFormat)));
            }),
        ];
    }

    private static bool Fixed(ISymbol hider)
        => hider is IParameterSymbol { ContainingSymbol: IMethodSymbol method } parameter
            ? OverriddenOrImplementedMembers(method).OfType<IMethodSymbol>().Any(held => !IsInSource(held) && held.Parameters.ElementAtOrDefault(parameter.Ordinal) is { } named
                && string.Equals(named.Name, parameter.Name, StringComparison.Ordinal))
            : OverriddenOrImplementedMembers(hider).Any(static held => !IsInSource(held));

    private static (ExpressionSyntax? Left, SimpleNameSyntax? Right) Written(ExpressionSyntax use)
        => use switch {
            QualifiedNameSyntax name => (name.Left, name.Right),
            MemberAccessExpressionSyntax access => (access.Expression, access.Name),
            AliasQualifiedNameSyntax { Alias.Identifier.RawKind: (int)SyntaxKind.GlobalKeyword } name => (null, name.Name),
            _ => (null, null),
        };

    private static ISymbol? Hidden(ExpressionSyntax use, ExpressionSyntax? left, SimpleNameSyntax right, SemanticModel model, CancellationToken token)
        => model.GetSymbolInfo(right, token).Symbol is { } target && !IsInSource(target)
        && (left is null ? target : model.GetSymbolInfo(left, token).Symbol) is INamespaceOrTypeSymbol owner
        && (left is null || (target is not INamespaceSymbol
            && (owner is INamespaceSymbol || model.GetImportScopes(use.SpanStart, token).Any(scope => scope.Imports.Any(import => IsSame(import.NamespaceOrType, owner))))))
        && Iterate(left, static held => held switch {
            QualifiedNameSyntax name
            => name.Left,
            MemberAccessExpressionSyntax access => access.Expression,
            _ => null,
        }).LastOrDefault() switch {
            AliasQualifiedNameSyntax { Alias.Identifier.RawKind: not (int)SyntaxKind.GlobalKeyword } => false,
            IdentifierNameSyntax root => model.GetAliasInfo(root, token) is null,
            _ => true,
        }
            ? (SyntaxFacts.IsInNamespaceOrTypeContext(use)
                ? model.LookupNamespacesAndTypes(use.SpanStart, name: right.Identifier.ValueText)
                : model.LookupSymbols(use.SpanStart, name: right.Identifier.ValueText))
                .FirstOrDefault(found => IsSame(found.ContainingAssembly, model.Compilation.Assembly) && found is not (INamespaceSymbol or IAliasSymbol) && !IsSame(found, target)
                    && (found is IMethodSymbol || !IsSame(MemberType(found), target))
                    && (found is not INamedTypeSymbol named || named.Arity == right.Arity) && !Fixed(found))
            : null;
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class AliasDeclarationRule() : CompilationStartAnalyzer(Descriptors.AliasDeclaration) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ConcurrentBag<(UsingDirectiveSyntax Directive, SyntaxToken Name, INamespaceOrTypeSymbol Target)> declared = [];
        return [
            new AnalyzerAction.SyntaxNode([SyntaxKind.UsingDirective], (node, analysis) => {
                if (node is UsingDirectiveSyntax { Alias.Name.Identifier: { IsMissing: false } name } directive
                    && analysis.SemanticModel.GetDeclaredSymbol(directive, analysis.CancellationToken) is { Target: var target })
                    declared.Add((directive, name, target));
            }),
            new AnalyzerAction.CompilationEnd(() => new Separation(host, declared)),
        ];
    }

    private sealed class Separation(
        CompilationStart host, ConcurrentBag<(UsingDirectiveSyntax Directive, SyntaxToken Name, INamespaceOrTypeSymbol Target)> declared) : CompilationAnalyzer {
        internal override ImmutableArray<OperationKind> Kinds => [];

        internal override void Analyze(IOperation found, OperationAnalysisContext analysis) { }

        internal override void End(CompilationAnalysisContext end) {
            ImmutableArray<(UsingDirectiveSyntax Directive, INamedTypeSymbol Target, ImmutableArray<SyntaxTree> Scope)> separable = [
                .. from row in declared
                   from target in External(row.Target)
                   select (row.Directive, target,
                       row.Directive.GlobalKeyword.IsKind(SyntaxKind.GlobalKeyword) ? end.Compilation.SyntaxTrees.ToImmutableArray() : [row.Directive.SyntaxTree]),
            ];
            ImmutableHashSet<string> written = [with(StringComparer.Ordinal), .. declared.Select(static row => row.Name.ValueText), .. separable.Select(static row => row.Target.Name)];
            ILookup<SyntaxTree, INamedTypeSymbol> used = (
                from tree in separable.SelectMany(static row => row.Scope).Distinct()
                from name in tree.GetRoot(end.CancellationToken).DescendantNodes(static node => node is not UsingDirectiveSyntax).OfType<SimpleNameSyntax>()
                where written.Contains(name.Identifier.ValueText) || written.Contains($"{name.Identifier.ValueText}Attribute")
                from type in External(host.Model(tree).GetSymbolInfo(name, end.CancellationToken).Symbol)
                select (Tree: tree, Type: type)).ToLookup(static row => row.Tree, static row => row.Type);
            bool Separates(INamedTypeSymbol target, ImmutableArray<SyntaxTree> scope)
                => scope.SelectMany(tree => used[tree]).ToImmutableArray() is var types && types.Any(type => IsSame(type, target))
                && types.Any(type => !IsSame(type, target) && type.Arity == target.Arity && string.Equals(type.Name, target.Name, StringComparison.Ordinal));
            ImmutableHashSet<UsingDirectiveSyntax> kept = [.. separable.Where(row => Separates(row.Target, row.Scope)).Select(static row => row.Directive)];
            foreach (SyntaxToken alias in declared.Where(row => !kept.Contains(row.Directive)).Select(static row => row.Name))
                end.ReportDiagnostic(Diagnostic.Create(Descriptors.AliasDeclaration, alias.GetLocation(), alias.ValueText));
        }

        private static ImmutableArray<INamedTypeSymbol> External(ISymbol? symbol)
            => (symbol is IMethodSymbol { MethodKind: MethodKind.Constructor, ContainingType: var built } ? built : symbol) is INamedTypeSymbol { ContainingType: null } type
                && !IsInSource(type) ? [type] : [];
    }
}
