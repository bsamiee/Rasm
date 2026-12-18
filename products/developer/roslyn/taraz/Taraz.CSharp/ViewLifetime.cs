using System.Buffers;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;

namespace Taraz.CSharp;

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class Views {
    internal static readonly ImmutableArray<string> s_types = [typeof(Memory<>).FullName, typeof(ReadOnlyMemory<>).FullName, typeof(Span<>).FullName, typeof(ReadOnlySpan<>).FullName];

    internal static IOperation? Source(IOperation operation, ImmutableArray<ISymbol> views)
        => operation switch {
            IInvocationOperation call when IsOneOf(call.TargetMethod, views) && Receiver(call) is { } receiver => receiver,
            IImplicitIndexerReferenceOperation { IndexerSymbol: var slice, Instance: var instance } when IsOneOf(slice, views) => instance,
            IPropertyReferenceOperation { Instance: { } instance, Property: var property } when IsOneOf(property, views) => instance,
            IConversionOperation { OperatorMethod: { } method, Operand: var operand } when IsOneOf(method, views) => operand,
            _ => null,
        };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class BorrowedMemoryEscapeRule() : CompilationStartAnalyzer(Descriptors.BorrowedMemoryEscape) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [new AnalyzerAction.Operation([OperationKind.Return, OperationKind.SimpleAssignment], host.Table(static start => new Lifetimes(start)).Escapes)];

    private static bool Outlives(IOperation operation, SyntaxNode scope, DataFlow flow)
        => operation switch {
            IReturnOperation or ISimpleAssignmentOperation { Target: IParameterReferenceOperation { Parameter.RefKind: RefKind.Out or RefKind.Ref } } => true,
            ISimpleAssignmentOperation { Target: ILocalReferenceOperation or IParameterReferenceOperation }
                => flow.Reads(operation).Any(read => !scope.Span.Contains(read.Syntax.Span) && ExplicitParent(read) is not (IIsPatternOperation or IBinaryOperation)),
            ISimpleAssignmentOperation { Target: IMemberReferenceOperation { Instance: null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } } target }
                => HasBackingField(target.Member)
                && !Root(operation).Descendants().Any(other => other.Syntax != target.Syntax && scope.Span.Contains(other.Syntax.Span)
                    && IsSame(ReferencedSymbol(other), target.Member) && IsWrite(other) && flow.Reaches(operation, other, static _ => false)),
            _ => false,
        };

    private static IEnumerable<(IOperation Resource, ISymbol? Variable, SyntaxNode Scope)> DeclaredResources(IVariableDeclarationGroupOperation declarations, SyntaxNode scope)
        => from declaration in declarations.Declarations
           from declarator in declaration.Declarators
           from value in declarator.Initializer is { Value: var value } ? [value] : ImmutableArray<IOperation>.Empty
           select (value, (ISymbol?)declarator.Symbol, scope);

    // --- [TABLES]

    private sealed class Lifetimes(CompilationStart host) {
        private static readonly string s_sequence = typeof(ReadOnlySequence<>).FullName;

        private readonly RuntimeSymbols _runtime = host.Table(static start => new RuntimeSymbols(start));

        private readonly ImmutableArray<ISymbol> _views = host.Members([.. Views.s_types.Append(s_sequence).Select(static view => $"T:{view}")]);

        private readonly ImmutableArray<ISymbol> _ownerViews = host.Members(
            $"T:{typeof(Memory<>).FullName}", $"T:{typeof(Span<>).FullName}", $"T:{typeof(ReadOnlySpan<>).FullName}");

        private readonly ImmutableArray<ISymbol> _owners = host.Members($"T:{typeof(IMemoryOwner<>).FullName}", $"T:{typeof(IBufferWriter<>).FullName}");

        private readonly ImmutableArray<ISymbol> _ownerMembers = host.Members($"P:{typeof(IMemoryOwner<>).FullName}.{nameof(IMemoryOwner<>.Memory)}");

        private readonly ImmutableArray<ISymbol> _slices = host.Members([
            .. Views.s_types.Append(s_sequence).Select(static view => $"O:{view}.{nameof(Memory<>.Slice)}"),
            .. Views.s_types.Select(static view => $"O:{view}.{WellKnownMemberNames.ImplicitConversionName}"),
            $"P:{typeof(Memory<>).FullName}.{nameof(Memory<>.Span)}", $"P:{typeof(ReadOnlyMemory<>).FullName}.{nameof(ReadOnlyMemory<>.Span)}",
            $"P:{s_sequence}.{nameof(ReadOnlySequence<>.First)}", $"P:{s_sequence}.FirstSpan",
        ]);

        private readonly ImmutableArray<ISymbol> _deferredCalls = [
            .. (host.Type(typeof(Enumerable))?.GetMembers() ?? []).Where(static member
                => member is IMethodSymbol { ReturnType.OriginalDefinition.SpecialType: SpecialType.System_Collections_Generic_IEnumerable_T } method && Mutations.TakesDelegate(method)),
            .. host.Table(static start => new LanguageExtSymbols(start)).Lifts,
        ];

        internal IEnumerable<Diagnostic> Escapes(IOperation operation, OperationAnalysisContext analysis)
            => from value in new[] { (operation as IReturnOperation)?.ReturnedValue ?? (operation as ISimpleAssignmentOperation)?.Value }.OfType<IOperation>()
               let resources = Resources(operation).ToImmutableArray()
               where !resources.IsEmpty
               let flow = host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken)
               let released = resources.RemoveAll(resource => !Outlives(operation, resource.Scope, flow))
               where !released.IsEmpty && ViewsReleased(value, released, flow)
               select Diagnostic.Create(Descriptors.BorrowedMemoryEscape, value.Syntax.GetLocation(), value.Syntax);

        private bool ViewsReleased(IOperation value, ImmutableArray<(IOperation Resource, ISymbol? Variable, SyntaxNode Scope)> resources, DataFlow flow)
            => SkipConversions(value) is IConditionalOperation { Condition: var condition, WhenTrue: var whenTrue, WhenFalse: { } whenFalse }
                && resources.Any(resource => ChoiceOn(resource.Resource, condition) is not null)
                ? ViewsReleased(whenTrue, [.. resources.Select(resource => ChoiceOn(resource.Resource, condition)?.WhenTrue is { } arm ? resource with { Resource = arm } : resource)], flow)
                    && ViewsReleased(whenFalse, [.. resources.Select(resource => ChoiceOn(resource.Resource, condition)?.WhenFalse is { } arm ? resource with { Resource = arm } : resource)], flow)
                : CopiesVariable(value, resources, flow) || (flow.ReachingDefinitions(value, view => Views.Source(view, _slices)) is { IsEmpty: false } origins
                    && resources.Select(resource => flow.ReachingDefinitions(resource.Resource)).Where(static definitions => definitions.Length is 1)
                        .SelectMany(static definitions => definitions).ToImmutableArray() is var released
                    && origins.All(origin => IsReleased(origin, released)
                        || (Owner(origin) is { } owner && (CopiesVariable(owner, resources, flow)
                            || (flow.ReachingDefinitions(owner) is { IsEmpty: false } sources && sources.All(source => IsReleased(source, released)))))
                        || DeferredFunctions(origin, flow).Any(function => function.Descendants().Any(read => Variable(read) is { } variable
                            && resources.Any(resource => IsSame(resource.Variable, variable))))));

        private static bool IsReleased(IOperation origin, ImmutableArray<IOperation> released)
            => released.Any(resource => (origin.Syntax == resource.Syntax && origin.Kind == resource.Kind)
                || (origin is IParameterReferenceOperation { Parameter: var parameter } && IsSame(Variable(resource), parameter)));

        private static IConditionalOperation? ChoiceOn(IOperation resource, IOperation condition)
            => SkipConversions(resource) is IConditionalOperation choice && IsSameValue(SkipConversions(choice.Condition), SkipConversions(condition)) ? choice : null;

        private static bool CopiesVariable(IOperation value, ImmutableArray<(IOperation Resource, ISymbol? Variable, SyntaxNode Scope)> resources, DataFlow flow)
            => TraverseBreadthFirst([SkipConversions(value)], copy => flow.Definitions(copy) is [var write] ? write switch {
                IVariableDeclaratorOperation { Initializer.Value: var source } => [SkipConversions(source)],
                ISimpleAssignmentOperation { Value: var source } => [SkipConversions(source)],
                _ => [],
            } : []).Any(copy => Variable(copy) is { } variable && resources.Any(resource => IsSame(resource.Variable, variable)));

        // --- [SCOPES]

        private IEnumerable<(IOperation Resource, ISymbol? Variable, SyntaxNode Scope)> Resources(IOperation operation)
            => Iterate(operation.Parent, static ancestor => ancestor.Parent).TakeWhile(static ancestor => ancestor is not (IAnonymousFunctionOperation or ILocalFunctionOperation))
                .SelectMany(ancestor => ancestor switch {
                    IUsingOperation { Resources: IVariableDeclarationGroupOperation group } => DeclaredResources(group, ancestor.Syntax),
                    IUsingOperation { Resources: var resource } => [(resource, Variable(SkipConversions(resource)), ancestor.Syntax)],
                    IBlockOperation { Operations: var steps } => steps.TakeWhile(step => step.Syntax.SpanStart < operation.Syntax.SpanStart).OfType<IUsingDeclarationOperation>()
                        .SelectMany(step => DeclaredResources(step.DeclarationGroup, ancestor.Syntax)),
                    ITryOperation { Finally: { Operations: var steps } cleanup } when !cleanup.Syntax.Span.Contains(operation.Syntax.Span)
                        => steps.Select(DisposedResource).OfType<IOperation>().Select(resource => (resource, Variable(SkipConversions(resource)), ancestor.Syntax)),
                    _ => [],
                });

        private IOperation? DisposedResource(IOperation? step)
            => step switch {
                IExpressionStatementOperation { Operation: var call } => DisposedResource(call),
                IAwaitOperation { Operation: var call } => DisposedResource(call),
                IConditionalAccessOperation { Operation: var resource, WhenNotNull: IInvocationOperation { TargetMethod: var method } } when _runtime.IsDispose(method) => resource,
                IInvocationOperation { Instance: { } resource, TargetMethod: var method } => _runtime.IsDispose(method) ? resource : DisposedResource(resource),
                _ => null,
            };

        // --- [ORIGINS]

        private IOperation? Owner(IOperation origin)
            => origin switch {
                IPropertyReferenceOperation { Instance: { Type: { } owner } instance, Property: var property } when IsOwnerView(property, property.Type, owner) => instance,
                IInvocationOperation { Instance: { Type: { } owner } instance, TargetMethod: var method } when IsOwnerView(method, method.ReturnType, owner)
                    && !method.Parameters.Any(parameter => parameter.Type is IArrayTypeSymbol || IsOneOf(parameter.Type, _views)) => instance,
                _ => null,
            };

        private bool IsOwnerView(ISymbol member, ITypeSymbol view, ITypeSymbol owner)
            => (member is IPropertySymbol { Name: nameof(IMemoryOwner<>.Memory) } or IPropertySymbol { ExplicitInterfaceImplementations.IsEmpty: false }
                && OverriddenOrImplementedMembers(member).Any(contract => IsOneOf(contract, _ownerMembers)))
            || (!IsInSource(member) && (IsOneOf(view, _ownerViews)
                || (IsOneOf(view, _views) && (IsOneOf(owner, _owners) || owner.AllInterfaces.Any(contract => IsOneOf(contract, _owners))))));

        private IEnumerable<IOperation> DeferredFunctions(IOperation origin, DataFlow flow)
            => TraverseBreadthFirst([SkipConversions(origin)], value => SkipConversions(value) switch {
                IDelegateCreationOperation { Target: var target } => [target],
                IInvocationOperation { TargetMethod: var method, Arguments: var arguments } when IsOneOf(method, _deferredCalls)
                    => arguments.Select(static argument => SkipConversions(argument.Value)),
                ILocalReferenceOperation local => flow.ReachingDefinitions(local).Select(SkipConversions),
                IMethodReferenceOperation { Method: { MethodKind: MethodKind.LocalFunction } local }
                    => Root(origin).Descendants().OfType<ILocalFunctionOperation>().Where(function => IsSame(function.Symbol, local)),
                _ => [],
            }).Where(static node => node is IAnonymousFunctionOperation or ILocalFunctionOperation);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class AdvancedBufferViewRule() : CompilationStartAnalyzer(Descriptors.AdvancedBufferView) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        string writer = typeof(IBufferWriter<>).FullName;
        string span = typeof(Span<>).FullName;
        string memory = typeof(Memory<>).FullName;
        ImmutableArray<ISymbol> advances = host.Members($"O:{writer}.{nameof(IBufferWriter<>.Advance)}");
        ImmutableArray<ISymbol> acquisitions = host.Members($"O:{writer}.{nameof(IBufferWriter<>.GetSpan)}", $"O:{writer}.{nameof(IBufferWriter<>.GetMemory)}");
        ImmutableArray<ISymbol> writableViews = host.Members($"T:{span}", $"T:{memory}");
        ImmutableArray<ISymbol> slices = host.Members(
            $"O:{span}.{nameof(Span<>.Slice)}", $"O:{memory}.{nameof(Memory<>.Slice)}", $"P:{memory}.{nameof(Memory<>.Span)}", $"P:{span}.Item(System.Int32)",
            "O:System.Runtime.InteropServices.MemoryMarshal.Cast", "O:System.Runtime.InteropServices.MemoryMarshal.AsBytes");
        bool AdvancesWriter(IInvocationOperation call, IOperation receiver, IOperation body, DataFlow flow)
            => call.Instance is { } instance
            && (call.TargetMethod.Name is nameof(IBufferWriter<>.Advance) || !call.TargetMethod.ExplicitInterfaceImplementations.IsEmpty)
            && OverriddenOrImplementedMembers(call.TargetMethod).Any(member => IsOneOf(member, advances))
            && (IsSameWriter(receiver, instance, body)
                || (receiver.Type?.IsReferenceType is true && instance.Type?.IsReferenceType is true
                    && flow.ReachingDefinitions(receiver) is [var acquired] && flow.ReachingDefinitions(instance) is [var advanced]
                    && (acquired.Syntax == advanced.Syntax || IsSameWriter(acquired, advanced, body))));
        bool IsAdvanced(IOperation view, IOperation use, DataFlow flow)
            => flow.ReachingDefinitions(view, value => Views.Source(value, slices)) is [IInvocationOperation { Instance: { } receiver } acquisition, ..] origins
            && origins.All(origin => origin.Syntax == acquisition.Syntax)
            && (acquisition.TargetMethod.Name is nameof(IBufferWriter<>.GetSpan) or nameof(IBufferWriter<>.GetMemory) || !acquisition.TargetMethod.ExplicitInterfaceImplementations.IsEmpty)
            && OverriddenOrImplementedMembers(acquisition.TargetMethod).Any(member => IsOneOf(member, acquisitions))
            && Root(use) is var body
            && flow.Before(use, step => step is IInvocationOperation call && (call.Syntax == acquisition.Syntax || AdvancesWriter(call, receiver, body, flow)))
                .Nearest.Any(step => step.Syntax != acquisition.Syntax && flow.Reaches(step, use, next => next.Syntax == acquisition.Syntax));
        IEnumerable<Diagnostic> Find(IOperation? view, IOperation use, OperationAnalysisContext analysis)
            => view is not null && IsAdvanced(view, use, host.Flow(use, analysis.GetControlFlowGraph(), analysis.CancellationToken))
                ? [Diagnostic.Create(Descriptors.AdvancedBufferView, view.Syntax.GetLocation(), view.Syntax)]
                : [];
        ImmutableArray<OperationKind> writes = [
            OperationKind.SimpleAssignment, OperationKind.CompoundAssignment, OperationKind.CoalesceAssignment, OperationKind.Increment, OperationKind.Decrement, OperationKind.Return,
        ];

        return advances.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference(host.Members($"O:{span}.{nameof(Span<>.Clear)}", $"O:{span}.{nameof(Span<>.Fill)}"), (operation, analysis)
                => Find((operation as IInvocationOperation)?.Instance, operation, analysis)),
            new AnalyzerAction.MemberReference(host.Members([
                .. Views.s_types.SelectMany(static view => new[] { $"O:{view}.{nameof(Span<>.CopyTo)}", $"O:{view}.{nameof(Span<>.TryCopyTo)}" }),
            ]), (operation, analysis) => Find(operation is IInvocationOperation { Arguments: [{ Value: var destination }] } ? destination : null, operation, analysis)),
            new AnalyzerAction.Operation(writes, (operation, analysis) => Find(WrittenView(operation, analysis.ContainingSymbol, writableViews), operation, analysis)),
        ];
    }

    private static IOperation? WrittenView(IOperation operation, ISymbol member, ImmutableArray<ISymbol> writableViews)
        => operation switch {
            IReturnOperation { ReturnedValue: { } result } when member is IMethodSymbol { ReturnsByRef: true } && IndexedView(result, writableViews) is { } view => view,
            IReturnOperation { ReturnedValue: { } result } when IsOneOf(result.Type, writableViews) => result,
            ISimpleAssignmentOperation { IsRef: true } => null,
            IAssignmentOperation { Target: var target } => IndexedView(target, writableViews),
            IIncrementOrDecrementOperation { Target: var target } => IndexedView(target, writableViews),
            _ => null,
        };

    private static IOperation? IndexedView(IOperation target, ImmutableArray<ISymbol> writableViews)
        => target switch {
            IPropertyReferenceOperation { Property.IsIndexer: true, Instance: { } instance } when IsOneOf(instance.Type, writableViews) => instance,
            IImplicitIndexerReferenceOperation { Instance: { } instance } when IsOneOf(instance.Type, writableViews) => instance,
            ILocalReferenceOperation { Local.RefKind: RefKind.Ref } local => local,
            _ => null,
        };

    private static bool IsSameWriter(IOperation? left, IOperation? right, IOperation body)
        => (left, right) switch {
            (IConversionOperation { Conversion: { IsIdentity: true } or { IsReference: true }, Operand: var operand }, _) => IsSameWriter(operand, right, body),
            (_, IConversionOperation { Conversion: { IsIdentity: true } or { IsReference: true }, Operand: var operand }) => IsSameWriter(left, operand, body),
            (IFieldReferenceOperation { Field: { IsReadOnly: true, RefKind: RefKind.None, Type.IsReferenceType: true } field, Instance: var first },
                IFieldReferenceOperation { Field: var other, Instance: var second }) when IsSame(field, other)
                && !body.DescendantsAndSelf().OfType<IFieldReferenceOperation>().Any(reference => IsSame(reference.Field, field) && IsWrite(reference))
                => IsSameWriter(first, second, body),
            (IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance },
                IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }) => true,
            (null, null) => true,
            ( { } first, { } second) when Variable(first) is (ILocalSymbol { RefKind: RefKind.None } or IParameterSymbol { RefKind: RefKind.None }) and var variable
                && IsSame(variable, Variable(second))
                => !References(body, variable).Any(static reference => IsWrite(reference)
                    || reference.Parent is IAddressOfOperation or ISimpleAssignmentOperation { IsRef: true }
                        or IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol.IsRef: true } }),
            _ => false,
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CachedCompilationRule() : CompilationStartAnalyzer(Descriptors.CachedCompilation) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> compilationTypes = host.Members(
            "T:Microsoft.CodeAnalysis.Compilation", "T:Microsoft.CodeAnalysis.SemanticModel", "T:Microsoft.CodeAnalysis.ISymbol", "T:Microsoft.CodeAnalysis.IOperation",
            "T:Microsoft.CodeAnalysis.AttributeData", "T:Microsoft.CodeAnalysis.TypedConstant", "T:Microsoft.CodeAnalysis.SyntaxTree", "T:Microsoft.CodeAnalysis.SyntaxNode",
            "T:Microsoft.CodeAnalysis.SyntaxToken", "T:Microsoft.CodeAnalysis.SyntaxTrivia", "T:Microsoft.CodeAnalysis.SyntaxNodeOrToken", "T:Microsoft.CodeAnalysis.SyntaxTokenList",
            "T:Microsoft.CodeAnalysis.SyntaxTriviaList", "T:Microsoft.CodeAnalysis.ChildSyntaxList", "T:Microsoft.CodeAnalysis.SyntaxReference", "T:Microsoft.CodeAnalysis.Location",
            "T:Microsoft.CodeAnalysis.Diagnostic", "T:Microsoft.CodeAnalysis.SymbolInfo", "T:Microsoft.CodeAnalysis.TypeInfo", "T:Microsoft.CodeAnalysis.FlowAnalysis.ControlFlowGraph",
            "T:Microsoft.CodeAnalysis.GeneratorSyntaxContext", "T:Microsoft.CodeAnalysis.GeneratorAttributeSyntaxContext");
        if (compilationTypes.IsEmpty) return [];

        const string Providers = "O:Microsoft.CodeAnalysis.IncrementalValueProviderExtensions";
        const string Syntax = "O:Microsoft.CodeAnalysis.SyntaxValueProvider";
        return [
            new AnalyzerAction.MemberReference(
                host.Members($"{Providers}.Select", $"{Providers}.SelectMany", $"{Syntax}.CreateSyntaxProvider", $"{Syntax}.ForAttributeWithMetadataName"), (operation, analysis)
                => operation is IInvocationOperation { Type: INamedTypeSymbol { TypeArguments: [var cached] } }
                    && TraverseBreadthFirst<ITypeSymbol>([cached], type => StoredTypes(type, analysis.CancellationToken), SymbolEqualityComparer.Default)
                        .FirstOrDefault(type => BaseTypesAndSelf(type).Concat(type.AllInterfaces).Any(contract => IsOneOf(contract, compilationTypes))) is { } stored
                        ? [Diagnostic.Create(
                            Descriptors.CachedCompilation, NameLocation(operation), cached.ToDisplayString(s_displayFormat), stored.ToDisplayString(s_displayFormat))]
                        : []),
        ];
    }

    private static IEnumerable<ITypeSymbol> StoredTypes(ITypeSymbol container, CancellationToken token)
        => container switch {
            IArrayTypeSymbol { ElementType: var element } => [element],
            INamedTypeSymbol { IsTupleType: true } tuple => tuple.TupleElements.Select(static element => element.Type),
            INamedTypeSymbol { TypeKind: not TypeKind.Delegate } type => [
                .. type.TypeKind is TypeKind.Class or TypeKind.Struct || type.AllInterfaces.Any(static contract => contract.SpecialType is SpecialType.System_Collections_IEnumerable)
                    ? type.TypeArguments : [],
                .. BaseTypesAndSelf(type).Skip(1).OfType<INamedTypeSymbol>().SelectMany(static ancestor => ancestor.TypeArguments),
                .. BaseTypesAndSelf(type.OriginalDefinition).SelectMany(static owner => owner.GetMembers()).OfType<IFieldSymbol>()
                    .Where(static field => !field.IsStatic).Select(static field => field.Type),
                .. type.IsClosed ? type.GetClosedDerivedTypeInfo(token).ClosedDerivedTypes : type.GetTypeMembers().Where(nested => InheritsFrom(nested.BaseType, type)),
            ],
            _ => [],
        };
}
