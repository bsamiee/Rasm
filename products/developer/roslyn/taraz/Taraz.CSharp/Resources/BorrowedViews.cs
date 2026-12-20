using System.Buffers;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.Collections;
using Taraz.CSharp.LanguageExt;
using Taraz.CSharp.Semantics;
using Taraz.CSharp.State;

namespace Taraz.CSharp.Resources;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Views(CompilationStart host) {
    private static readonly string s_sequence = typeof(ReadOnlySequence<>).FullName;
    private static readonly ImmutableArray<string> s_types = [typeof(Memory<>).FullName, typeof(ReadOnlyMemory<>).FullName, typeof(Span<>).FullName, typeof(ReadOnlySpan<>).FullName];

    private readonly ImmutableArray<ISymbol> _slices = host.Members([
        .. s_types.Append(s_sequence).Select(static view => $"O:{view}.{nameof(Memory<>.Slice)}"),
        .. s_types.Select(static view => $"O:{view}.{WellKnownMemberNames.ImplicitConversionName}"),
        $"P:{typeof(Memory<>).FullName}.{nameof(Memory<>.Span)}", $"P:{typeof(ReadOnlyMemory<>).FullName}.{nameof(ReadOnlyMemory<>.Span)}",
        $"P:{s_sequence}.{nameof(ReadOnlySequence<>.First)}", $"P:{s_sequence}.FirstSpan",
        $"O:{typeof(MemoryExtensions).FullName}.{nameof(MemoryExtensions.AsMemory)}", $"O:{typeof(MemoryExtensions).FullName}.{nameof(MemoryExtensions.AsSpan)}",
        "O:System.Runtime.InteropServices.MemoryMarshal.Cast", "O:System.Runtime.InteropServices.MemoryMarshal.AsBytes",
    ]);

    internal ImmutableArray<ISymbol> Types { get; } = host.Members([.. s_types.Append(s_sequence).Select(static view => $"T:{view}")]);

    internal ImmutableArray<ISymbol> Writable { get; } = host.Members($"T:{typeof(Span<>).FullName}", $"T:{typeof(Memory<>).FullName}");

    internal ImmutableArray<ISymbol> Copies { get; } = host.Members([
        .. s_types.SelectMany(static view => new[] { $"O:{view}.{nameof(Span<>.CopyTo)}", $"O:{view}.{nameof(Span<>.TryCopyTo)}" }),
    ]);

    internal IOperation? Source(IOperation operation)
        => operation switch {
            IObjectCreationOperation { Type: var type, Arguments: var arguments } when IsOneOf(type, Types)
                => arguments.FirstOrDefault(static argument => argument.Parameter is { Ordinal: 0, Type: IArrayTypeSymbol })?.Value,
            IInvocationOperation call when IsOneOf(call.TargetMethod, _slices) => Receiver(call),
            IImplicitIndexerReferenceOperation { IndexerSymbol: var slice, Instance: var instance } when IsOneOf(slice, _slices) => instance,
            IPropertyReferenceOperation { Instance: { } instance, Property: var property } when IsOneOf(property, _slices) => instance,
            IConversionOperation { OperatorMethod: { } method, Operand: var operand } when IsOneOf(method, _slices) => operand,
            _ => null,
        };

    internal IOperation? WritableSource(IOperation operation)
        => operation is IPropertyReferenceOperation { Property.IsIndexer: true, Instance: { } span } && IsOneOf(span.Type, Writable) ? span : Source(operation);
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

    // --- [TABLES]

    private sealed class Lifetimes(CompilationStart host) {
        private readonly Disposal _runtime = host.Table(static start => new Disposal(start));

        private readonly Views _views = host.Table(static start => new Views(start));

        private readonly ImmutableArray<ISymbol> _ownerViews = host.Members(
            $"T:{typeof(Memory<>).FullName}", $"T:{typeof(Span<>).FullName}", $"T:{typeof(ReadOnlySpan<>).FullName}");

        private readonly ImmutableArray<ISymbol> _owners = host.Members($"T:{typeof(IMemoryOwner<>).FullName}", $"T:{typeof(IBufferWriter<>).FullName}");

        private readonly ImmutableArray<ISymbol> _ownerMembers = host.Members($"P:{typeof(IMemoryOwner<>).FullName}.{nameof(IMemoryOwner<>.Memory)}");

        private readonly ImmutableArray<ISymbol> _deferredCalls = [
            .. (host.Type(typeof(Enumerable))?.GetMembers() ?? []).Where(static member
                => member is IMethodSymbol { ReturnType.OriginalDefinition.SpecialType: SpecialType.System_Collections_Generic_IEnumerable_T } method && Mutations.TakesDelegate(method)),
            .. host.Table(static start => new LanguageExtSymbols(start)).Lifts,
        ];

        internal IEnumerable<Diagnostic> Escapes(IOperation operation, OperationAnalysisContext analysis) {
            IOperation? value = operation switch {
                IReturnOperation result => result.ReturnedValue,
                ISimpleAssignmentOperation write => write.Value,
                _ => null,
            };
            if (value is null || Resources(operation).ToArray() is not [_, ..] resources) return [];

            DataFlow flow = host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken);
            ImmutableArray<(IOperation Resource, ISymbol? Variable)> released = [
                .. from resource in resources
                   where Outlives(operation, resource.Scope, flow)
                   select (resource.Resource, resource.Variable),
            ];
            return !released.IsEmpty && ViewsReleased(value, released, flow, analysis.CancellationToken)
                ? [Diagnostic.Create(Descriptors.BorrowedMemoryEscape, value.Syntax.GetLocation(), value.Syntax)]
                : [];
        }

        private bool ViewsReleased(IOperation value, ImmutableArray<(IOperation Resource, ISymbol? Variable)> resources, DataFlow flow, CancellationToken token)
            => SkipConversions(value) is IConditionalOperation { Condition: var condition, WhenTrue: var whenTrue, WhenFalse: { } whenFalse }
                && resources.Any(resource => ChoiceOn(resource.Resource, condition) is not null)
                ? ViewsReleased(whenTrue, [.. resources.Select(resource => ChoiceOn(resource.Resource, condition)?.WhenTrue is { } arm ? resource with { Resource = arm } : resource)], flow, token)
                    && ViewsReleased(whenFalse, [.. resources.Select(resource => ChoiceOn(resource.Resource, condition)?.WhenFalse is { } arm ? resource with { Resource = arm } : resource)], flow, token)
                : CopiesVariable(value, resources, flow) || (flow.ReachingDefinitions(value, _views.Source) is { IsEmpty: false } origins
                    && resources.Select(resource => flow.ReachingDefinitions(resource.Resource)).Where(static definitions => definitions.Length is 1)
                        .SelectMany(static definitions => definitions).ToImmutableArray() is var released
                    && origins.All(origin => IsReleased(origin, released)
                        || (Owner(origin) is { } owner && (CopiesVariable(owner, resources, flow)
                            || (flow.ReachingDefinitions(owner) is { IsEmpty: false } sources && sources.All(source => IsReleased(source, released)))))
                        || DeferredFunctions(origin, flow, token).Any(function => function.Descendants().Any(read => Variable(read) is { } variable
                            && resources.Any(resource => IsSame(resource.Variable, variable))))));

        private static bool IsReleased(IOperation origin, ImmutableArray<IOperation> released)
            => released.Any(resource => (origin.Syntax == resource.Syntax && origin.Kind == resource.Kind)
                || (origin is IParameterReferenceOperation { Parameter: var parameter } && IsSame(Variable(resource), parameter)));

        private static IConditionalOperation? ChoiceOn(IOperation resource, IOperation condition)
            => SkipConversions(resource) is IConditionalOperation choice && IsSameValue(SkipConversions(choice.Condition), SkipConversions(condition)) ? choice : null;

        private static bool CopiesVariable(IOperation value, ImmutableArray<(IOperation Resource, ISymbol? Variable)> resources, DataFlow flow)
            => TraverseBreadthFirst([SkipConversions(value)], copy => flow.Definitions(copy) is [var write] ? write switch {
                IVariableDeclaratorOperation { Initializer.Value: var source } => [SkipConversions(source)],
                ISimpleAssignmentOperation { Value: var source } => [SkipConversions(source)],
                _ => [],
            } : []).Any(copy => Variable(copy) is { } variable && resources.Any(resource => IsSame(resource.Variable, variable)));

        // --- [SCOPES]

        private IEnumerable<(IOperation Resource, ISymbol? Variable, SyntaxNode Scope)> Resources(IOperation operation)
            => Iterate(operation.Parent, static ancestor => ancestor.Parent).TakeWhile(static ancestor => ancestor is not (IAnonymousFunctionOperation or ILocalFunctionOperation))
                .SelectMany(ancestor => ancestor switch {
                    IUsingOperation => DeclaredOperations.UsingResources(ancestor).Select(item => (item.Resource, item.Variable, ancestor.Syntax)),
                    IBlockOperation { Operations: var steps } => steps.TakeWhile(step => step.Syntax.SpanStart < operation.Syntax.SpanStart).OfType<IUsingDeclarationOperation>()
                        .SelectMany(DeclaredOperations.UsingResources).Select(item => (item.Resource, item.Variable, ancestor.Syntax)),
                    ITryOperation { Finally: { Operations: var steps } cleanup } when !cleanup.Syntax.Span.Contains(operation.Syntax.Span)
                        => steps.Select(_runtime.ReleasedValue).OfType<IOperation>().Select(resource => (resource, Variable(SkipConversions(resource)), ancestor.Syntax)),
                    _ => [],
                });

        // --- [ORIGINS]

        private IOperation? Owner(IOperation origin)
            => origin switch {
                IPropertyReferenceOperation { Instance: { Type: { } owner } instance, Property: var property } when IsOwnerView(property, property.Type, owner) => instance,
                IInvocationOperation { Instance: { Type: { } owner } instance, TargetMethod: var method } when IsOwnerView(method, method.ReturnType, owner)
                    && !method.Parameters.Any(parameter => parameter.Type is IArrayTypeSymbol || IsOneOf(parameter.Type, _views.Types)) => instance,
                _ => null,
            };

        private bool IsOwnerView(ISymbol member, ITypeSymbol view, ITypeSymbol owner)
            => (member is IPropertySymbol { Name: nameof(IMemoryOwner<>.Memory) } or IPropertySymbol { ExplicitInterfaceImplementations.IsEmpty: false }
                && OverriddenOrImplementedMembers(member).Any(contract => IsOneOf(contract, _ownerMembers)))
            || (!IsInSource(member) && (IsOneOf(view, _ownerViews)
                || (IsOneOf(view, _views.Types) && (IsOneOf(owner, _owners) || owner.AllInterfaces.Any(contract => IsOneOf(contract, _owners))))));

        private IEnumerable<IOperation> DeferredFunctions(IOperation origin, DataFlow flow, CancellationToken token)
            => TraverseBreadthFirst([SkipConversions(origin)], value => SkipConversions(value) switch {
                IDelegateCreationOperation { Target: var target } => [target],
                IInvocationOperation { TargetMethod: var method, Arguments: var arguments } when IsOneOf(method, _deferredCalls)
                    => arguments.Select(static argument => SkipConversions(argument.Value)),
                ILocalReferenceOperation local => flow.ReachingDefinitions(local).Select(SkipConversions),
                IMethodReferenceOperation when host.Callback(value, token) is { } callback => [callback],
                _ => [],
            }).Where(static node => node is IAnonymousFunctionOperation or ILocalFunctionOperation);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class AdvancedBufferViewRule() : CompilationStartAnalyzer(Descriptors.AdvancedBufferView) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        string writer = typeof(IBufferWriter<>).FullName;
        string span = typeof(Span<>).FullName;
        Views views = host.Table(static start => new Views(start));
        ImmutableArray<ISymbol> advances = host.Members($"O:{writer}.{nameof(IBufferWriter<>.Advance)}");
        ImmutableArray<ISymbol> acquisitions = host.Members($"O:{writer}.{nameof(IBufferWriter<>.GetSpan)}", $"O:{writer}.{nameof(IBufferWriter<>.GetMemory)}");
        bool AdvancesWriter(IInvocationOperation call, IOperation receiver, IOperation body, DataFlow flow)
            => call.Instance is { } instance
            && (call.TargetMethod.Name is nameof(IBufferWriter<>.Advance) || !call.TargetMethod.ExplicitInterfaceImplementations.IsEmpty)
            && OverriddenOrImplementedMembers(call.TargetMethod).Any(member => IsOneOf(member, advances))
            && (IsSameWriter(receiver, instance, body)
                || (receiver.Type?.IsReferenceType is true && instance.Type?.IsReferenceType is true
                    && flow.SameOrigin(receiver, instance, static _ => false)));
        bool IsAdvanced(IOperation view, IOperation use, DataFlow flow)
            => flow.ReachingDefinitions(view, views.WritableSource) is [IInvocationOperation { Instance: { } receiver } acquisition, ..] origins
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
            new AnalyzerAction.MemberReference(views.Copies, (operation, analysis)
                => Find(operation is IInvocationOperation { Arguments: [{ Value: var destination }] } ? destination : null, operation, analysis)),
            new AnalyzerAction.Operation(writes, (operation, analysis) => Find(WrittenView(operation, analysis.ContainingSymbol, views.Writable), operation, analysis)),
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
        bool RetainsCompilation(ITypeSymbol type) => BaseTypesAndSelf(type).Concat(type.AllInterfaces).Any(contract => IsOneOf(contract, compilationTypes));
        return compilationTypes.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference(host.Table(static start => new GeneratorSteps(start)).Projections, (operation, analysis)
                => operation is IInvocationOperation { Type: INamedTypeSymbol { TypeArguments: [var cached] } }
                    && TypeComponent.From([cached], item => RetainsCompilation(item.Type) ? [] : StoredTypes(item.Type, analysis.CancellationToken))
                        .Select(static item => item.Type).FirstOrDefault(RetainsCompilation) is { } stored
                        ? [Diagnostic.Create(
                            Descriptors.CachedCompilation, NameLocation(operation), cached.ToDisplayString(s_displayFormat), stored.ToDisplayString(s_displayFormat))]
                        : []),
        ];
    }

    private static IEnumerable<TypeComponent> StoredTypes(ITypeSymbol container, CancellationToken token)
        => container switch {
            IArrayTypeSymbol array => [new(array.ElementType)],
            INamedTypeSymbol { IsTupleType: true } tuple => tuple.TupleElements.Select(static element => new TypeComponent(element.Type)),
            INamedTypeSymbol { TypeKind: not TypeKind.Delegate } type => [
                .. BaseTypesAndSelf(type).SelectMany(TypeComponent.Fields),
                .. BaseTypesAndSelf(type).OfType<INamedTypeSymbol>().Where(static owner => !IsInSource(owner)
                    && (owner.TypeKind is TypeKind.Class or TypeKind.Struct || owner.AllInterfaces.Any(static contract => contract.SpecialType is SpecialType.System_Collections_IEnumerable)))
                    .SelectMany(static owner => owner.TypeArguments).Select(static argument => new TypeComponent(argument)),
                .. TypeComponent.Variants(type, symbol: null, token),
            ],
            _ => [],
        };
}
