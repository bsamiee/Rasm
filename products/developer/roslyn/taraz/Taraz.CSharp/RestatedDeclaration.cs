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
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        IMethodSymbol? currentMethod = GetMethods(host.Type(typeof(MethodBase)), nameof(MethodBase.GetCurrentMethod)).FirstOrDefault();
        IMethodSymbol? entryPoint = host.Compilation.GetEntryPoint(token);
        return [
            new AnalyzerAction.NamedType(type => type.GetMembers().OfType<IMethodSymbol>().Where(CanShareBody).Skip(1).Any() ? new MethodBodies(type, currentMethod, entryPoint) : null),
        ];
    }

    private static bool CanShareBody(IMethodSymbol method)
        => method is {
            MethodKind: MethodKind.Ordinary, DeclaredAccessibility: not Accessibility.Public,
            IsAsync: false, IsVirtual: false, IsOverride: false, IsPartialDefinition: false, PartialDefinitionPart: null, Arity: 0,
            ReturnsByRef: false, ReturnsByRefReadonly: false, ExplicitInterfaceImplementations.IsEmpty: true, IsImplicitlyDeclared: false,
        } && !ImplementsInterfaceMember(method);

    private sealed record Body(IMethodSymbol Method, ImmutableArray<OperationShape> Operations) {
        private readonly int _hash = Operations.Aggregate(
            (Method.IsStatic, Method.IsReadOnly, Method.Parameters.Length).GetHashCode(), static (hash, operation) => (hash, operation).GetHashCode());

        public override int GetHashCode() => _hash;

        public bool Equals([NotNullWhen(true)] Body? other)
            => other is not null && _hash == other._hash && Method.IsStatic == other.Method.IsStatic && Method.IsReadOnly == other.Method.IsReadOnly
            && Method.Parameters.Length == other.Method.Parameters.Length
            && SymbolEqualityComparer.IncludeNullability.Equals(Method.ReturnType, other.Method.ReturnType)
            && Method.ReturnNullableAnnotation == other.Method.ReturnNullableAnnotation
            && Method.Parameters.Zip(other.Method.Parameters, static (left, right) => left.NullableAnnotation == right.NullableAnnotation
                && SymbolEqualityComparer.IncludeNullability.Equals(left.Type, right.Type)).All(static same => same)
            && Operations.SequenceEqual(other.Operations);
    }

    private sealed class MethodBodies(INamedTypeSymbol type, IMethodSymbol? currentMethod, IMethodSymbol? entryPoint) : ScopeAnalyzer<Body, SymbolAnalysisContext> {
        internal override bool ReadsBlocks => true;

        protected override IEnumerable<Body> Facts(OperationBlockAnalysisContext block)
            => block.OwningSymbol is IMethodSymbol method && !IsSame(method, entryPoint) && IsSame(method.ContainingType, type) && CanShareBody(method)
                && method.GetAttributes().IsEmpty && method.GetReturnTypeAttributes().IsEmpty
                && method.Parameters.All(static parameter
                    => parameter is { RefKind: RefKind.None, ScopedKind: ScopedKind.None, IsParams: false, IsOptional: false } && parameter.GetAttributes().IsEmpty)
                && block.OperationBlocks is [var operation] && Ownership.Block(operation) is { } root
                && root.DescendantsAndSelf().ToImmutableArray() is var operations
                && operations.Where(static part => part is IBinaryOperation or IUnaryOperation or IInvocationOperation or IObjectCreationOperation or IConditionalOperation
                    or ISwitchExpressionOperation or IAssignmentOperation or IWithOperation or IInterpolationOperation).Skip(1).Any()
                && method.Parameters.Concat(operations.SelectMany(DeclaredVariables)).Distinct(SymbolEqualityComparer.Default)
                    .Select(static (variable, index) => (Variable: variable, Index: index))
                    .ToImmutableDictionary(static row => row.Variable, static row => row.Index, SymbolEqualityComparer.Default) is var ordinals
                && operations.Select(part => OperationShape.Of(part, variable => ordinals.TryGetValue(variable, out int ordinal) ? ordinal : null, currentMethod))
                    .ToImmutableArray() is var shapes
                && shapes.All(static shape => shape.Kind is not OperationKind.None)
                    ? [new(method, shapes)]
                    : [];

        protected override IEnumerable<Diagnostic> Find(ImmutableArray<Body> facts, SymbolAnalysisContext end)
            => from copies in facts.OrderBy(static body => body.Method.Locations[0].SourceTree?.FilePath, StringComparer.Ordinal)
                   .ThenBy(static body => body.Method.Locations[0].SourceSpan.Start).GroupBy(static body => body)
               let origin = copies.Key.Method
               from copy in copies.Skip(1).Select(static body => body.Method)
               where !string.Equals(copy.Name, origin.Name, StringComparison.Ordinal)
               select Diagnostic.Create(Descriptors.DuplicateBody, copy.Locations[0], [origin.Locations[0]], copy.Name, origin.Name);

        private static IEnumerable<ISymbol> DeclaredVariables(IOperation operation)
            => operation switch {
                IAnonymousFunctionOperation function => function.Symbol.Parameters,
                IVariableDeclaratorOperation declarator => [declarator.Symbol],
                ILocalReferenceOperation { IsDeclaration: true, Local: var local } => [local],
                IDeclarationPatternOperation { DeclaredSymbol: { } local } => [local],
                IRecursivePatternOperation { DeclaredSymbol: { } local } => [local],
                IListPatternOperation { DeclaredSymbol: { } local } => [local],
                _ => [],
            };
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ValueFactoryOverloadRule() : CompilationStartAnalyzer(Descriptors.ValueFactoryOverload) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [
            new AnalyzerAction.Symbol([SymbolKind.NamedType], static (type, _)
                => from overloads in ((INamedTypeSymbol)type).GetMembers().OfType<IMethodSymbol>()
                       .Where(static method => !method.IsImplicitlyDeclared && !method.IsOverride && method.ExplicitInterfaceImplementations.IsEmpty)
                       .GroupBy(static method => method.Name, StringComparer.Ordinal)
                   where overloads.Skip(1).Any()
                   let methods = overloads.Where(static method => !ImplementsInterfaceMember(method)).ToImmutableArray()
                   from method in methods
                   from pair in (
                       from value in method.Parameters
                       where value is { RefKind: RefKind.None or RefKind.In, Type: ITypeParameterSymbol } && TakesDelegateOver(method, value)
                       from other in methods
                       where method.Arity == other.Arity && method.Parameters.Length == other.Parameters.Length
                       let factory = other.Parameters[value.Ordinal]
                       where IsFactoryOf(factory, value) && TakesDelegateOver(other, factory) && method.IsStatic == other.IsStatic && method.RefKind == other.RefKind
                           && IsSameInSlots(method.ReturnType, other.ReturnType)
                           && method.Parameters.Zip(other.Parameters, (left, right) => left.Ordinal == value.Ordinal
                               || (HasSamePassing(left, right) && left.IsParams == right.IsParams && left.HasExplicitDefaultValue == right.HasExplicitDefaultValue
                                   && (!left.HasExplicitDefaultValue || Equals(left.ExplicitDefaultValue, right.ExplicitDefaultValue))
                                   && IsSameInSlots(left.Type, right.Type))).All(static same => same)
                       select (Value: value, Factory: factory)).Take(1)
                   select Diagnostic.Create(
                       Descriptors.ValueFactoryOverload, method.Locations[0], [pair.Factory.ContainingSymbol.Locations[0]], DisplayName(method), pair.Value.Name, pair.Factory.Name)),
        ];

    private static bool IsFactoryOf(IParameterSymbol factory, IParameterSymbol value)
        => FactoryResult(factory) is { } result && value.Type is ITypeParameterSymbol type && IsSameSlot(type, result) && type.NullableAnnotation == result.NullableAnnotation
        && HasSamePassing(value, factory);

    private static ITypeParameterSymbol? FactoryResult(IParameterSymbol parameter)
        => parameter.Type is INamedTypeSymbol {
            DelegateInvokeMethod: { Parameters.IsEmpty: true, ReturnsByRef: false, ReturnsByRefReadonly: false, ReturnType: ITypeParameterSymbol result },
        } ? result : null;

    private static bool TakesDelegateOver(IMethodSymbol method, IParameterSymbol input)
        => (input.Type as ITypeParameterSymbol ?? FactoryResult(input)) is { } type
        && method.Parameters.Any(parameter => parameter.Ordinal != input.Ordinal && parameter.Type is INamedTypeSymbol { DelegateInvokeMethod: { } invoke }
            && (ContainsTypeParameter(invoke.ReturnType, type) || invoke.Parameters.Any(argument => ContainsTypeParameter(argument.Type, type))));

    private static bool HasSamePassing(IParameterSymbol left, IParameterSymbol right) => left.RefKind == right.RefKind && left.ScopedKind == right.ScopedKind && left.IsOptional == right.IsOptional;

    private static bool IsSameSlot(ITypeParameterSymbol left, ITypeParameterSymbol right)
        => SymbolEqualityComparer.Default.Equals(left, right)
        || (left.TypeParameterKind is TypeParameterKind.Method && right.TypeParameterKind is TypeParameterKind.Method && left.Ordinal == right.Ordinal);

    private static bool IsSameInSlots(ITypeSymbol left, ITypeSymbol right)
        => left.NullableAnnotation == right.NullableAnnotation && (left, right) switch {
            (ITypeParameterSymbol first, ITypeParameterSymbol second) => IsSameSlot(first, second),
            (IArrayTypeSymbol first, IArrayTypeSymbol second) => first.Rank == second.Rank && IsSameInSlots(first.ElementType, second.ElementType),
            (IPointerTypeSymbol first, IPointerTypeSymbol second) => IsSameInSlots(first.PointedAtType, second.PointedAtType),
            (INamedTypeSymbol first, INamedTypeSymbol second) when IsSame(first, second)
                => (first.ContainingType is null || (second.ContainingType is { } owner && IsSameInSlots(first.ContainingType, owner)))
                && first.TypeArguments.Zip(second.TypeArguments, IsSameInSlots).All(static same => same),
            _ => SymbolEqualityComparer.IncludeNullability.Equals(left, right),
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class FuncEquivalentDelegateRule() : CompilationStartAnalyzer(Descriptors.FuncEquivalentDelegate) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) => [new AnalyzerAction.CompilationEnd(() => new MarshaledTypes(host))];

    private sealed class MarshaledTypes(CompilationStart host) : ScopeAnalyzer<ITypeSymbol, CompilationAnalysisContext> {
        private readonly INamedTypeSymbol _object = host.Compilation.GetSpecialType(SpecialType.System_Object);

        private readonly INamedTypeSymbol? _eventArgs = host.Type(typeof(EventArgs));

        private readonly INamedTypeSymbol? _libraryImport = host.Type("T:System.Runtime.InteropServices.LibraryImportAttribute");

        private readonly INamedTypeSymbol? _generatedInterface = host.Type("T:System.Runtime.InteropServices.Marshalling.GeneratedComInterfaceAttribute");

        private readonly ImmutableArray<ISymbol> _functionPointerCalls = host.Members(
            "O:System.Runtime.InteropServices.Marshal.GetFunctionPointerForDelegate", "O:System.Runtime.InteropServices.Marshal.GetDelegateForFunctionPointer");

        internal override ImmutableArray<OperationKind> Kinds => [OperationKind.Invocation];

        protected override IEnumerable<ITypeSymbol> Facts(IOperation operation, OperationAnalysisContext analysis)
            => operation is IInvocationOperation { TargetMethod: var method, Arguments: var arguments } && IsOneOf(method, _functionPointerCalls)
                ? method.TypeArguments.Concat(arguments.Select(static argument => SkipConversions(argument.Value) switch {
                    ITypeOfOperation { TypeOperand: var type } => type,
                    var value => value.Type,
                }).OfType<ITypeSymbol>())
                : [];

        protected override IEnumerable<Diagnostic> Find(ImmutableArray<ITypeSymbol> facts, CompilationAnalysisContext end) {
            ImmutableArray<INamedTypeSymbol> types = [.. CallGraph.Types(end.Compilation.Assembly.GlobalNamespace)];
            if (types.All(static type => type.TypeKind is not TypeKind.Delegate)) return [];

            ImmutableHashSet<ISymbol> marshaled = [
                with(DeclarationComparer.s_shared),
                .. TraverseBreadthFirst<ITypeSymbol>(
                    facts.Concat(
                        from type in types
                        from method in type.GetMembers().OfType<IMethodSymbol>()
                        where method.IsExtern || type.IsComImport || (FindAttribute(method, _libraryImport) ?? FindAttribute(type, _generatedInterface)) is not null
                        from part in SignatureTypes(method)
                        select part),
                    static part => part switch {
                        IArrayTypeSymbol array => [array.ElementType],
                        IPointerTypeSymbol pointer => [pointer.PointedAtType],
                        INamedTypeSymbol { DelegateInvokeMethod: { } invoke } => SignatureTypes(invoke),
                        INamedTypeSymbol when IsInSource(part)
                            => BaseTypesAndSelf(part).Where(IsInSource).SelectMany(static type => type.GetMembers().OfType<IFieldSymbol>())
                                .Where(static field => !field.IsStatic).Select(static field => field.Type),
                        _ => [],
                    },
                    SymbolEqualityComparer.Default),
            ];
            return from type in types
                   where type.TypeKind is TypeKind.Delegate && !marshaled.Contains(type) && RestatesFunc(type)
                   select Diagnostic.Create(Descriptors.FuncEquivalentDelegate, type.Locations.FirstOrDefault(), type.Name);
        }

        private bool RestatesFunc(INamedTypeSymbol type)
            => type.DelegateInvokeMethod is { ReturnsByRef: false, ReturnsByRefReadonly: false } invoke && type.GetAttributes().IsEmpty
            && type.TypeParameters.All(static parameter => !parameter.HasReferenceTypeConstraint && !parameter.HasValueTypeConstraint
                && !parameter.HasUnmanagedTypeConstraint && !parameter.HasNotNullConstraint && !parameter.HasConstructorConstraint && parameter.ConstraintTypes.IsEmpty)
            && invoke.GetReturnTypeAttributes().IsEmpty
            && invoke.Parameters.All(static parameter
                => parameter is { RefKind: RefKind.None, IsParams: false, IsOptional: false, HasExplicitDefaultValue: false, ScopedKind: ScopedKind.None }
                && parameter.GetAttributes().IsEmpty)
            && !(invoke is { ReturnsVoid: true, Parameters: [var sender, var data] } && IsSame(sender.Type, _object) && _eventArgs is not null && InheritsFrom(data.Type, _eventArgs))
            && _object.ContainingNamespace.GetTypeMembers(
                invoke.ReturnsVoid ? nameof(Action) : nameof(Func<>), invoke.Parameters.Length + (invoke.ReturnsVoid ? 0 : 1)) is [var generic]
            && SignatureTypes(invoke).Zip(generic.TypeParameters, static (argument, parameter)
                => argument is not (IPointerTypeSymbol or IFunctionPointerTypeSymbol or IErrorTypeSymbol)
                    && argument.SpecialType is not (SpecialType.System_TypedReference or SpecialType.System_ArgIterator or SpecialType.System_RuntimeArgumentHandle)
                    && (parameter.AllowsRefLikeType || (!argument.IsRefLikeType && argument is not ITypeParameterSymbol { AllowsRefLikeType: true }))).All(static accepted => accepted);

        private static IEnumerable<ITypeSymbol> SignatureTypes(IMethodSymbol method) => method.Parameters.Select(static parameter => parameter.Type).Append(method.ReturnType);
    }
}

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

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ShadowedNameRule() : CompilationStartAnalyzer(Descriptors.ShadowedName) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ConcurrentDictionary<SyntaxTree, ImmutableHashSet<string>> namesByTree = new();
        ConcurrentDictionary<string, bool> isMemberName = new(StringComparer.Ordinal);
        bool IsDeclared(SyntaxTree tree, string name, CancellationToken cancellation)
            => namesByTree.GetOrAdd(tree, source => [
                    with(StringComparer.Ordinal),
                    .. source.GetRoot(cancellation).DescendantTokens()
                        .Where(static identifier => identifier.IsKind(SyntaxKind.IdentifierToken) && identifier.Parent is not SimpleNameSyntax).Select(static identifier => identifier.ValueText),
                ]).Contains(name)
            || isMemberName.GetOrAdd(name, member => host.Compilation.ContainsSymbolsWithName(member, SymbolFilter.TypeAndMember, cancellation));

        return [
            new AnalyzerAction.Syntax([SyntaxKind.QualifiedName, SyntaxKind.SimpleMemberAccessExpression, SyntaxKind.AliasQualifiedName], (node, analysis)
                => node is ExpressionSyntax use && Split(use) is (var qualifier, { } name) && IsDeclared(use.SyntaxTree, name.Identifier.ValueText, analysis.CancellationToken)
                    && !use.AncestorsAndSelf().Any(static part => part is UsingDirectiveSyntax || (part.Parent is BaseNamespaceDeclarationSyntax declaration && declaration.Name == part))
                    && HidingSymbol(use, qualifier, name, analysis.SemanticModel, analysis.CancellationToken) is { } symbol
                        ? [Diagnostic.Create(Descriptors.ShadowedName, use.GetLocation(), use, symbol.ToDisplayString(SymbolDisplayFormat.MinimallyQualifiedFormat))]
                        : []),
        ];
    }

    private static (ExpressionSyntax? Qualifier, SimpleNameSyntax? Name) Split(ExpressionSyntax use)
        => use switch {
            QualifiedNameSyntax name => (name.Left, name.Right),
            MemberAccessExpressionSyntax access => (access.Expression, access.Name),
            AliasQualifiedNameSyntax { Alias.Identifier.RawKind: (int)SyntaxKind.GlobalKeyword } name => (null, name.Name),
            _ => (null, null),
        };

    private static ISymbol? HidingSymbol(ExpressionSyntax use, ExpressionSyntax? qualifier, SimpleNameSyntax name, SemanticModel model, CancellationToken token)
        => model.GetSymbolInfo(name, token).Symbol is { } target && !IsInSource(target)
        && (qualifier is null ? target : model.GetSymbolInfo(qualifier, token).Symbol) is INamespaceOrTypeSymbol owner
        && (qualifier is null || (target is not INamespaceSymbol
            && (model.GetImportScopes(use.SpanStart, token).Any(scope => scope.Imports.Any(import => IsSame(import.NamespaceOrType, owner)))
                || (owner is INamespaceSymbol && ContainingSymbols(model.GetEnclosingSymbol(use.SpanStart, token)).Any(container => IsSame(container, owner))))))
        && Iterate(qualifier, static part => Split(part).Qualifier).LastOrDefault() switch {
            AliasQualifiedNameSyntax { Alias.Identifier.RawKind: not (int)SyntaxKind.GlobalKeyword } => false,
            IdentifierNameSyntax root => model.GetAliasInfo(root, token) is null,
            _ => true,
        }
            ? (SyntaxFacts.IsInNamespaceOrTypeContext(use)
                ? model.LookupNamespacesAndTypes(use.SpanStart, name: name.Identifier.ValueText)
                : model.LookupSymbols(use.SpanStart, name: name.Identifier.ValueText))
                .FirstOrDefault(symbol => IsSame(symbol.ContainingAssembly, model.Compilation.Assembly) && symbol is not (INamespaceSymbol or IAliasSymbol) && !IsSame(symbol, target)
                    && (symbol is IMethodSymbol || !IsSame(MemberType(symbol), target))
                    && (symbol is not INamedTypeSymbol type || type.Arity == name.Arity) && !HasExternalName(symbol))
            : null;

    private static bool HasExternalName(ISymbol symbol)
        => symbol is IParameterSymbol { ContainingSymbol: { } owner } parameter
            ? OverriddenOrImplementedMembers(owner).Any(contract => !IsInSource(contract)
                && (contract switch { IMethodSymbol method => method.Parameters, IPropertySymbol property => property.Parameters, _ => [] })
                    .ElementAtOrDefault(parameter.Ordinal) is { } original && string.Equals(original.Name, parameter.Name, StringComparison.Ordinal))
            : OverriddenOrImplementedMembers(symbol).Any(static contract => !IsInSource(contract));
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class AliasDeclarationRule() : CompilationStartAnalyzer(Descriptors.AliasDeclaration) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableHashSet<string> aliases = [
            with(StringComparer.Ordinal),
            .. host.Compilation.SyntaxTrees
                .SelectMany(tree => tree.GetRoot(token).DescendantNodes(static node => node is CompilationUnitSyntax or BaseNamespaceDeclarationSyntax))
                .OfType<UsingDirectiveSyntax>().Select(static directive => directive.Alias).OfType<NameEqualsSyntax>().Select(static alias => alias.Name.Identifier.ValueText),
        ];
        bool SeparatesSameNames(INamedTypeSymbol target, UsingDirectiveSyntax directive, CancellationToken cancellation)
            => (from tree in directive.GlobalKeyword.IsKind(SyntaxKind.GlobalKeyword) ? host.Compilation.SyntaxTrees : [directive.SyntaxTree]
                from name in tree.GetRoot(cancellation).DescendantNodes(static node => node is not UsingDirectiveSyntax).OfType<SimpleNameSyntax>()
                where name.Parent is not (NameColonSyntax or NameEqualsSyntax)
                let text = name.Identifier.ValueText
                where aliases.Contains(text) || string.Equals(text, target.Name, StringComparison.Ordinal) || string.Equals($"{text}Attribute", target.Name, StringComparison.Ordinal)
                select ReferencedType(host.Model(tree).GetSymbolInfo(name, cancellation).Symbol)).OfType<INamedTypeSymbol>().ToImmutableArray() is var types
            && types.Any(type => IsSame(type, target))
            && types.Any(type => !IsSame(type, target) && type.Arity == target.Arity && string.Equals(type.Name, target.Name, StringComparison.Ordinal));
        return aliases.IsEmpty ? [] : [
            new AnalyzerAction.Syntax([SyntaxKind.UsingDirective], (node, analysis)
                => node is UsingDirectiveSyntax { Alias.Name.Identifier: { IsMissing: false } alias } directive
                    && analysis.SemanticModel.GetDeclaredSymbol(directive, analysis.CancellationToken) is { Target: var target }
                    && !(ReferencedType(target) is { } type && SeparatesSameNames(type, directive, analysis.CancellationToken))
                        ? [Diagnostic.Create(Descriptors.AliasDeclaration, alias.GetLocation(), alias.ValueText)]
                        : []),
        ];
    }

    private static INamedTypeSymbol? ReferencedType(ISymbol? symbol)
        => (symbol is IMethodSymbol { MethodKind: MethodKind.Constructor, ContainingType: var created } ? created : symbol) is INamedTypeSymbol { ContainingType: null } type
            && !IsInSource(type) ? type : null;
}
