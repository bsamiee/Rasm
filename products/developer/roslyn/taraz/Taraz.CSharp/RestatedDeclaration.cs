using System.Collections.Immutable;
using System.Diagnostics.CodeAnalysis;
using System.Reflection;
using Microsoft.CodeAnalysis;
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
                && block.OperationBlocks is [var operation] && SourceOperations.Block(operation) is { } root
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
                       .GroupBy(static method => (method.Name, method.Arity, method.Parameters.Length, method.IsStatic, method.RefKind))
                   where overloads.Skip(1).Any()
                   let methods = overloads.Where(static method => !ImplementsInterfaceMember(method)).ToImmutableArray()
                   from method in methods
                   from pair in (
                       from value in method.Parameters
                       where value is { RefKind: RefKind.None or RefKind.In, Type: ITypeParameterSymbol } && TakesDelegateOver(method, value)
                       from other in methods
                       where other.Parameters[value.Ordinal].Type is INamedTypeSymbol { DelegateInvokeMethod: { Parameters.IsEmpty: true, RefKind: RefKind.None } }
                       let bound = other.Arity is 0 ? other : other.Construct(method.TypeArguments, method.TypeArgumentNullableAnnotations)
                       where SymbolEqualityComparer.IncludeNullability.Equals(method.ReturnType, bound.ReturnType) && method.ReturnNullableAnnotation == bound.ReturnNullableAnnotation
                           && method.Parameters.Zip(bound.Parameters, (left, right) => Matches(left, right, value.Ordinal)).All(static same => same)
                       select (Value: value, Factory: other.Parameters[value.Ordinal])).Take(1)
                   select Diagnostic.Create(
                       Descriptors.ValueFactoryOverload, method.Locations[0], [pair.Factory.ContainingSymbol.Locations[0]], DisplayName(method), pair.Value.Name, pair.Factory.Name)),
        ];

    private static bool Matches(IParameterSymbol input, IParameterSymbol candidate, int ordinal)
        => input.RefKind == candidate.RefKind && input.ScopedKind == candidate.ScopedKind && input.IsOptional == candidate.IsOptional
        && input.IsParams == candidate.IsParams && input.HasExplicitDefaultValue == candidate.HasExplicitDefaultValue
        && (!input.HasExplicitDefaultValue || Equals(input.ExplicitDefaultValue, candidate.ExplicitDefaultValue))
        && (input.Ordinal == ordinal
            ? candidate.Type is INamedTypeSymbol { DelegateInvokeMethod: { } invoke } && input.NullableAnnotation == invoke.ReturnNullableAnnotation
                && SymbolEqualityComparer.IncludeNullability.Equals(input.Type, invoke.ReturnType)
            : input.NullableAnnotation == candidate.NullableAnnotation && SymbolEqualityComparer.IncludeNullability.Equals(input.Type, candidate.Type));

    private static bool TakesDelegateOver(IMethodSymbol method, IParameterSymbol input)
        => input.Type is ITypeParameterSymbol type && method.Parameters.Any(parameter => parameter.Type is INamedTypeSymbol { DelegateInvokeMethod: { } invoke }
            && (ContainsTypeParameter(invoke.ReturnType, type) || invoke.Parameters.Any(argument => ContainsTypeParameter(argument.Type, type))));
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
