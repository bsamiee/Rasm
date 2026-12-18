using System.Buffers;
using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;

namespace Taraz.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class StatementRule() : CompilationStartAnalyzer(Descriptors.Statement) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ExpressionForms forms = host.Table(static start => new ExpressionForms(start));
        return [
            new AnalyzerAction.Operation(
                [
                    OperationKind.Loop, OperationKind.Conditional, OperationKind.Switch, OperationKind.Try, OperationKind.SimpleAssignment, OperationKind.CompoundAssignment,
                    OperationKind.Increment, OperationKind.Decrement, OperationKind.CoalesceAssignment,
                ],
                (operation, analysis) => forms.Find(operation, analysis.CancellationToken) is var (name, kind, replacement)
                    ? [Diagnostic.Create(Descriptors.Statement, operation.Syntax.GetFirstToken().GetLocation(), name, kind, replacement)]
                    : []),
        ];
    }

    // --- [SCOPES]

    private static IEnumerable<IOperation> EnclosingOperations(IOperation operation)
        => Iterate(operation.Parent, static child => child.Parent).TakeWhile(static ancestor => ancestor is not (IAnonymousFunctionOperation or ILocalFunctionOperation));

    private static IEnumerable<ILoopOperation> EnclosingLoops(IOperation operation) => EnclosingOperations(operation).OfType<ILoopOperation>();

    private static bool IsFollowedBy(IOperation first, IOperation last)
        => Iterate(first, static operation => operation.Parent switch {
            ILoopOperation loop => loop,
            IBlockOperation { Parent: ILoopOperation loop } => loop,
            _ => null,
        }).Any(producer => EnclosingOperations(last).Any(consumer =>
            consumer.Parent is IBlockOperation block && block == producer.Parent && consumer.Syntax.SpanStart > producer.Syntax.SpanStart));

    private static bool IsSingleAssignment(IOperation assignment, ILocalSymbol local, CancellationToken token)
        => assignment is ISimpleAssignmentOperation && !EnclosingLoops(assignment).Any() && ContainingBody(assignment) is var body
        && local.DeclaringSyntaxReferences is [var declaration] && body.Syntax.Span.Contains(declaration.Span)
        && (declaration.GetSyntax(token) is VariableDeclaratorSyntax { Initializer: null }
            || EnclosingOperations(assignment).OfType<ITryOperation>().Any(attempt => attempt.Finally is { } cleanup
                && attempt.Body.Syntax.Span.Contains(assignment.Syntax.Span) && Locals(cleanup).Contains(local, SymbolEqualityComparer.Default)))
        && !body.Descendants().Any(operation => operation is IBranchOperation { BranchKind: BranchKind.GoTo }
            || (operation is ILocalReferenceOperation reference && reference.Parent != assignment && IsSame(reference.Local, local) && IsWrite(reference)));

    // --- [OPERATIONS]

    private static IEnumerable<IOperation> TargetElements(IOperation? target)
        => target switch {
            ITupleOperation tuple => tuple.Elements.SelectMany(TargetElements),
            IDeclarationExpressionOperation declaration => TargetElements(declaration.Expression),
            null => [],
            _ => [target],
        };

    private static IOperation? WrittenTarget(IOperation operation)
        => operation switch {
            IAssignmentOperation assignment => assignment.Target,
            IIncrementOrDecrementOperation step => step.Target,
            _ => null,
        };

    private static ILocalSymbol? ReassignedLocal(IOperation operation)
        => WrittenTarget(operation) is ILocalReferenceOperation { IsDeclaration: false, Local: { IsRef: false, IsConst: false } local } ? local : null;

    private static IEnumerable<ILocalSymbol> Locals(IOperation operation) => operation.DescendantsAndSelf().OfType<ILocalReferenceOperation>().Select(static reference => reference.Local);

    private static IOperation? OnlyStep(IOperation? operation)
        => operation switch {
            IBlockOperation block => SingleOperation(block),
            IExpressionStatementOperation statement => SkipConversions(statement.Operation),
            _ => operation,
        };

    private static ISymbol? AssignedSymbol(IOperation? branch)
        => OnlyStep(branch) is IAssignmentOperation { Target: var target } ? TargetSymbol(SkipConversions(target)) ?? Variable(SkipConversions(target)) : null;

    private static bool ReturnsValue(IOperation? branch) => (branch is IBlockOperation { Operations: [var step] } ? step : branch) is IReturnOperation { ReturnedValue: not null };

    private static bool CanMoveToLambda(IBlockOperation body, ICatchClauseOperation clause)
        => !body.Descendants().Any(operation => operation switch {
            IAwaitOperation or IThrowOperation or IAddressOfOperation or IInvalidOperation => true,
            IReturnOperation { Syntax: ReturnStatementSyntax { Expression: RefExpressionSyntax } } => true,
            IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance, Type.IsValueType: true } => true,
            IParameterReferenceOperation { Parameter.RefKind: not RefKind.None } or ILocalReferenceOperation { Local.IsRef: true } => true,
            ILocalReferenceOperation { Local: var local } when clause.Locals.Contains(local, SymbolEqualityComparer.Default) => true,
            _ => operation.Type is { IsRefLikeType: true } or { TypeKind: TypeKind.Pointer or TypeKind.FunctionPointer or TypeKind.Dynamic }
                or ITypeParameterSymbol { AllowsRefLikeType: true },
        });

    private static bool ThrowsOnlyByOperator(IOperation value)
        => value.DescendantsAndSelf().ToImmutableArray() is var operations
        && operations.All(static operation => operation is IArrayElementReferenceOperation or ILocalReferenceOperation or IParameterReferenceOperation
            or ILiteralOperation or IParenthesizedOperation or IConversionOperation { OperatorMethod: null }
            or IBinaryOperation { OperatorMethod: null } or IUnaryOperation { OperatorMethod: null })
        && operations.Any(static operation => operation is IArrayElementReferenceOperation or IConversionOperation { IsChecked: true }
            or IUnaryOperation { IsChecked: true } or IBinaryOperation { IsChecked: true }
            or IBinaryOperation {
                OperatorKind: BinaryOperatorKind.Divide or BinaryOperatorKind.Remainder,
                Type.SpecialType: SpecialType.System_Int32 or SpecialType.System_UInt32 or SpecialType.System_Int64
                    or SpecialType.System_UInt64 or SpecialType.System_IntPtr or SpecialType.System_UIntPtr,
            });

    // --- [VIEWS]

    private sealed class Views(CompilationStart host) {
        private readonly RuntimeSymbols _runtime = host.Table(static start => new RuntimeSymbols(start));

        private readonly ImmutableArray<IMethodSymbol> _bulkWriters = [
            .. host.Members($"T:{typeof(BinaryPrimitives).FullName}", "T:System.Numerics.Tensors.TensorPrimitives", "T:SixLabors.ImageSharp.PixelFormats.PixelOperations`1")
                .OfType<INamedTypeSymbol>().Where(static owner => !IsInSource(owner)).SelectMany(static owner => owner.GetMembers().OfType<IMethodSymbol>()).Where(TakesWritableView),
        ];

        private readonly ImmutableArray<IMethodSymbol> _streamReads = [
            .. host.Members($"O:{typeof(Stream).FullName}.{nameof(Stream.Read)}", "O:System.IO.Stream.ReadAtLeast", "O:System.IO.Stream.ReadExactly").OfType<IMethodSymbol>()
                .Where(TakesWritableView),
        ];

        private readonly ImmutableArray<ISymbol> _streamPosition = host.Members($"P:{typeof(Stream).FullName}.{nameof(Stream.Position)}");

        private readonly ImmutableArray<ISymbol> _appends = host.Members($"O:{typeof(StringBuilder).FullName}.{nameof(StringBuilder.Append)}");

        private readonly ImmutableArray<ISymbol> _arrayAllocators = host.Members("M:System.GC.AllocateUninitializedArray``1(System.Int32,System.Boolean)");

        private readonly ImmutableArray<INamedTypeSymbol> _spanOwners = [
            .. host.Members("T:CommunityToolkit.HighPerformance.Buffers.SpanOwner`1", "T:CommunityToolkit.HighPerformance.Buffers.MemoryOwner`1")
                .OfType<INamedTypeSymbol>().Where(static type => !IsInSource(type)),
        ];

        private readonly ImmutableArray<ISymbol> _reshapes = host.Members(
            $"O:{typeof(MemoryMarshal).FullName}.{nameof(MemoryMarshal.Cast)}", $"O:{typeof(MemoryMarshal).FullName}.{nameof(MemoryMarshal.AsBytes)}",
            "O:CommunityToolkit.HighPerformance.SpanExtensions.AsSpan2D", "O:CommunityToolkit.HighPerformance.ReadOnlySpanExtensions.AsSpan2D");

        private readonly ImmutableArray<IMethodSymbol> _memoryConversions = [
            .. new[] { typeof(Memory<>), typeof(ReadOnlyMemory<>) }.Select(host.Type).SelectMany(static type => GetMethods(type, WellKnownMemberNames.ImplicitConversionName)),
        ];

        private readonly ConditionalWeakTable<IOperation, ImmutableHashSet<ISymbol>> _ownedArrays = new();

        // --- [TYPES]

        internal static bool IsView(ITypeSymbol? type) => IndexerKind(type) is not RefKind.None;

        internal static bool IsWritable(ITypeSymbol? type) => IndexerKind(type) is RefKind.Ref;

        private static RefKind IndexerKind(ITypeSymbol? type)
            => type is INamedTypeSymbol { IsRefLikeType: true, OriginalDefinition: var view } && !IsInSource(view)
                ? view.GetMembers().OfType<IPropertySymbol>().Where(static property => property.IsIndexer).Select(static indexer => indexer.RefKind)
                    .FirstOrDefault(static kind => kind is not RefKind.None)
                : RefKind.None;

        private static bool TakesWritableView(IMethodSymbol method) => method.Parameters.Any(static parameter => IsWritable(parameter.Type));

        // --- [WRITES]

        internal bool IsStreamRead(IInvocationOperation call) => IsOneOf(call.TargetMethod, _streamReads);

        internal bool IsSeek(IOperation operation, ImmutableHashSet<ISymbol> streams)
            => operation is ISimpleAssignmentOperation { Target: IPropertyReferenceOperation { Property: var property, Instance: { } stream } }
            && OverriddenMembersAndSelf(property).Any(member => IsOneOf(member, _streamPosition)) && Variable(SkipConversions(stream)) is { } variable && streams.Contains(variable);

        internal bool IsTextWrite(IInvocationOperation call)
            => IsOneOf(call.TargetMethod, _appends) && call.Arguments.Any(static argument => argument.Value is IInterpolatedStringHandlerCreationOperation) && ReadsView(call);

        internal static bool ReadsView(IOperation operation) => operation.DescendantsAndSelf().Any(static part => IndexedView(part) is not null);

        internal IEnumerable<IOperation> FilledViews(IInvocationOperation call)
            => call switch {
                { Instance: { } view, TargetMethod: { Name: nameof(Span<>.Fill) or nameof(Span<>.Clear), ContainingType: var owner } } when IsWritable(owner) => [view],
                { TargetMethod: var method } when IsStreamRead(call) || IsOneOf(method, _bulkWriters)
                    || (method is { Name: nameof(Span<>.CopyTo) or nameof(Span<>.TryCopyTo), ContainingType: var source } && IsView(source))
                    => call.Arguments.Where(static argument => IsWritable(argument.Parameter?.Type)).Select(static argument => argument.Value),
                _ => [],
            };

        internal IEnumerable<IOperation> WrittenBuffers(IOperation operation)
            => operation is IInvocationOperation call ? FilledViews(call) : TargetElements(WrittenTarget(operation)).Select(Buffer).OfType<IOperation>();

        internal static IOperation? Buffer(IOperation target)
            => SkipConversions(target) switch {
                IArrayElementReferenceOperation { ArrayReference: var array } => array,
                IPropertyReferenceOperation { Property.RefKind: RefKind.Ref } or IImplicitIndexerReferenceOperation { IndexerSymbol: IPropertySymbol { RefKind: RefKind.Ref } }
                    => IndexedView(target) is { } view && IsWritable(view.Type) ? view : null,
                IPropertyReferenceOperation { Property.ContainingType.IsValueType: true, Instance: { } owner } => Buffer(owner),
                IFieldReferenceOperation { Field.ContainingType.IsValueType: true, Instance: { } owner } => Buffer(owner),
                ILocalReferenceOperation { Local: { RefKind: RefKind.Ref } local } => FirstAncestor<IForEachLoopOperation>(target,
                    loop => IsWritable(SkipConversions(loop.Collection).Type) && loop.Locals.Contains(local, SymbolEqualityComparer.Default))?.Collection,
                _ => null,
            };

        internal static IOperation? IndexedView(IOperation operation)
            => operation switch {
                IPropertyReferenceOperation { Property.IsIndexer: true, Instance: { } instance } when IsView(instance.Type) => instance,
                IImplicitIndexerReferenceOperation { Instance: var instance } when IsView(instance.Type) => instance,
                _ => null,
            };

        // --- [ARRAYS]

        internal ImmutableHashSet<ISymbol> OwnedArrays(IOperation body) => _ownedArrays.GetValue(body, FindOwnedArrays);

        private ImmutableHashSet<ISymbol> FindOwnedArrays(IOperation body) {
            ILookup<ISymbol?, ILocalReferenceOperation> reads = body.Descendants().OfType<ILocalReferenceOperation>()
                .ToLookup(static reference => reference.Local, SymbolEqualityComparer.Default);
            return [
                with(SymbolEqualityComparer.Default),
                .. from declaration in body.Descendants().OfType<IVariableDeclaratorOperation>()
                   where ContainingBody(declaration) == body && declaration.Initializer is not null && (SkipConversions(declaration.Initializer.Value) switch {
                       IArrayCreationOperation { Type: IArrayTypeSymbol { Rank: 1 } } => true,
                       IInvocationOperation { TargetMethod: var allocator } => IsOneOf(allocator, _arrayAllocators)
                           || (allocator.Name is nameof(Span<>.ToArray) && IsView(allocator.ContainingType)),
                       _ => false,
                   }) && reads[declaration.Symbol].All(read => ContainingBody(read) == body && KeepsArrayLocal(read))
                   select (ISymbol)declaration.Symbol,
            ];
        }

        private bool KeepsArrayLocal(ILocalReferenceOperation read)
            => ExplicitParent(read) switch {
                IArrayElementReferenceOperation element => Iterate<IOperation>(element, static part => part.Parent switch {
                    IFieldReferenceOperation { Field.ContainingType.IsValueType: true } field when field.Instance == part => field,
                    IPropertyReferenceOperation { Property.ContainingType.IsValueType: true } property when property.Instance == part => property,
                    _ => null,
                }).Last() is var slot
                    && slot.Syntax.Parent is not RefExpressionSyntax && ExplicitParent(slot) is not (IAddressOfOperation or IArgumentOperation { Parameter.RefKind: not RefKind.None }),
                IPropertyReferenceOperation { Property: { Name: nameof(Array.Length), ContainingType.SpecialType: SpecialType.System_Array } } => true,
                IArgumentOperation { Parent: IInvocationOperation view } when IsOneOf(view.TargetMethod, _runtime.Spans)
                    => ExplicitParent(view) is IInvocationOperation writer && writer.Instance == view && FilledViews(writer).Any(),
                _ => Iterate<IOperation>(read, value => value.Parent switch {
                    ITupleOperation or IConversionOperation { OperatorMethod: null } or IArgumentOperation or IInvocationOperation or IObjectCreationOperation => value.Parent,
                    IConversionOperation conversion when IsOneOf(conversion.OperatorMethod, _memoryConversions) => conversion,
                    _ => null,
                }).Last().Parent is IReturnOperation,
            };

        // --- [REGIONS]

        internal (ISymbol? Root, IPropertySymbol? Projection) Region(IOperation value, bool isWritten, ImmutableHashSet<ISymbol> reassigned, ILookup<ISymbol?, IOperation> initializers)
            => SkipConversions(value) switch {
                IPropertyReferenceOperation { Property: var property, Instance: { } instance } when IsOneOf(property.ContainingType, _spanOwners)
                    && Variable(SkipConversions(instance)) is { } owner && !reassigned.Contains(owner) => (owner, property),
                IConversionOperation { OperatorMethod: { Name: WellKnownMemberNames.ImplicitConversionName, ContainingType: var converter }, Operand: var operand } when IsView(converter)
                    => Region(operand, isWritten, reassigned, initializers),
                IInvocationOperation { TargetMethod: var method } call
                    when (IsOneOf(method, _reshapes) || (isWritten && method.Name is "GetColumn" && IsWritable(method.ContainingType))) && Receiver(call) is { } receiver
                    => Region(receiver, isWritten, reassigned, initializers),
                ILocalReferenceOperation { Local: var local } reference when !reassigned.Contains(local) && initializers[local].FirstOrDefault() is { } initial
                    && initial.Syntax.Span.End < reference.Syntax.SpanStart && Region(initial, isWritten, reassigned, initializers) is { Root: not null } region => region,
                var operand when Variable(operand) is { } variable && !reassigned.Contains(variable) => (variable, null),
                _ => default,
            };
    }

    // --- [EFFECTS]

    private sealed record MethodEffects(bool HasAction, ImmutableArray<IMethodSymbol> Calls, ImmutableHashSet<int> FilledParameters);

    private sealed class Effects(CompilationStart host, Views views) {
        private readonly RuntimeSymbols _runtime = host.Table(static start => new RuntimeSymbols(start));

        private readonly Mutations _mutations = host.Table(static start => new Mutations(start));

        private readonly INamedTypeSymbol? _unit = host.Table(static start => new LanguageExtSymbols(start)).Unit;

        private readonly ImmutableArray<ISymbol> _saveLayers = [.. host.Members("O:SkiaSharp.SKCanvas.SaveLayer").Where(static method => !IsInSource(method))];

        private readonly ConcurrentDictionary<IMethodSymbol, MethodEffects> _methodEffects = new(SymbolEqualityComparer.Default);

        private readonly ConcurrentDictionary<IMethodSymbol, bool> _hasAction = new(SymbolEqualityComparer.Default);

        internal bool IsAction(IOperation operation, CancellationToken token)
            => IsExternalAction(operation) || (operation is IInvocationOperation { TargetMethod: var method } && IsInSource(method)
                && _hasAction.GetOrAdd(method.OriginalDefinition, definition => TraverseBreadthFirst<IMethodSymbol>(
                    [definition], caller => EffectsOf(caller, token).Calls, SymbolEqualityComparer.Default).Any(callee => EffectsOf(callee, token).HasAction)));

        internal bool IsUnitAction(IOperation operation)
            => operation switch {
                IInvocationOperation { TargetMethod: { MethodKind: MethodKind.DelegateInvoke, ReturnsVoid: true } } => true,
                IInvocationOperation { Type: var result } => IsSame(result, _unit),
                IConditionalAccessOperation { WhenNotNull: var access } => IsUnitAction(SkipConversions(access)),
                ISimpleAssignmentOperation { Target: IDiscardOperation, Value: var value } => IsUnitAction(SkipConversions(value)),
                _ => false,
            };

        internal IEnumerable<IOperation> WrittenBuffers(IOperation operation, CancellationToken token)
            => views.WrittenBuffers(operation).ToImmutableArray() is { IsEmpty: false } buffers ? buffers
                : operation is IInvocationOperation { TargetMethod: var method, Arguments: var arguments } && IsInSource(method)
                    ? arguments.Where(argument => argument.Parameter is { } parameter && Views.IsWritable(parameter.Type)
                        && EffectsOf(method, token).FilledParameters.Contains(parameter.Ordinal)).Select(static argument => argument.Value)
                    : [];

        internal bool PassesEachItem(IForEachLoopOperation loop, CancellationToken token)
            => (loop.Body is IBlockOperation { Operations: var steps } ? steps : [loop.Body]) is { IsEmpty: false } body && body.All(step
                => Locals(step).Intersect(loop.Locals, SymbolEqualityComparer.Default).Any() && step switch {
                    IExpressionStatementOperation { Operation: IInvocationOperation { TargetMethod: { MethodKind: MethodKind.Ordinary, ReturnsVoid: true } method } call }
                        => !_mutations.IsMutator(method) && IsAction(call, token),
                    IForEachLoopOperation nested => PassesEachItem(nested, token),
                    _ => false,
                });

        private bool IsExternalAction(IOperation operation)
            => operation switch {
                IInvocationOperation { TargetMethod: var method } call => (method is { MethodKind: MethodKind.Ordinary, ReturnsVoid: true } && !IsInSource(method))
                    || IsOneOf(method, _saveLayers) || views.FilledViews(call).Any(),
                IConditionalAccessOperation { WhenNotNull: var access } => IsExternalAction(SkipConversions(access)),
                ISimpleAssignmentOperation { Target: IDiscardOperation, Value: IInvocationOperation { TargetMethod: var method } } => _runtime.IsImported(method),
                ISimpleAssignmentOperation { Target: IPropertyReferenceOperation { Property.SetMethod: { } setter } } => !IsInSource(setter),
                _ => false,
            };

        private MethodEffects EffectsOf(IMethodSymbol method, CancellationToken token)
            => _methodEffects.GetOrAdd(method.OriginalDefinition, definition => {
                ImmutableArray<IOperation> steps = [
                    .. from declaration in (definition.PartialImplementationPart ?? definition).DeclaringSyntaxReferences
                       where definition.ReturnsVoid && IsNonVirtual(definition)
                       from body in new[] {
                           host.Operation(declaration.GetSyntax(token), token) switch {
                               IMethodBodyOperation { BlockBody: var block, ExpressionBody: var expression } => block ?? expression,
                               ILocalFunctionOperation { Body: var block } => block,
                               _ => null,
                           },
                       }.OfType<IBlockOperation>()
                       from statement in body.Descendants().OfType<IExpressionStatementOperation>()
                       where ContainingBody(statement) == ContainingBody(body)
                       select SkipConversions(statement.Operation),
                ];
                return new(
                    steps.Any(step => IsExternalAction(step) || IsUnitAction(step)),
                    [
                        .. steps.OfType<IInvocationOperation>().Select(static call => call.TargetMethod.OriginalDefinition)
                            .Where(static callee => callee.ReturnsVoid && IsInSource(callee) && IsNonVirtual(callee)),
                    ],
                    [
                        .. steps.SelectMany(views.WrittenBuffers).Select(static buffer => Variable(SkipConversions(buffer))).OfType<IParameterSymbol>()
                            .Where(parameter => IsSame(parameter.ContainingSymbol, definition)).Select(static parameter => parameter.Ordinal),
                    ]);
            });
    }

    // --- [LOOPS]

    private sealed record BufferLoop(ImmutableHashSet<ISymbol> State, ImmutableHashSet<IOperation> BufferCalls);

    private sealed class ExpressionForms {
        private readonly Views _views;

        private readonly Effects _effects;

        private readonly INamedTypeSymbol? _exception;

        private readonly INamedTypeSymbol? _sequence;

        private readonly bool _hasTryLift;

        private readonly ImmutableArray<ISymbol> _iterations;

        private readonly ConditionalWeakTable<IOperation, ConcurrentDictionary<ILoopOperation, BufferLoop?>> _bufferLoops = new();

        internal ExpressionForms(CompilationStart host) {
            LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
            _views = new(host);
            _effects = new(host, _views);
            _exception = host.Type(typeof(Exception));
            _sequence = host.Type(typeof(ReadOnlySequence<>));
            _hasTryLift = package.TryLifts.Any(static method => method.IsStatic && !IsInSource(method));
            _iterations = [
                .. package.Methods("ForEach", "Iter", "Do"),
                .. host.Members($"O:{typeof(List<>).FullName}.{nameof(List<>.ForEach)}", $"O:{typeof(Array).FullName}.{nameof(Array.ForEach)}"),
            ];
        }

        internal (string Name, string Kind, string Replacement)? Find(IOperation operation, CancellationToken token)
            => operation switch {
                ILoopOperation loop => FindBufferLoop(loop, token) is not null || (loop is IForEachLoopOperation iteration && _effects.PassesEachItem(iteration, token))
                    ? null
                    : (loop.Syntax.GetFirstToken().ValueText, "loop", "a query or `Fold`"),
                IConditionalOperation { Type: null } conditional => HasNoExpression(conditional, token)
                        || (conditional.Parent is IConditionalOperation { WhenFalse: var alternative } && alternative == conditional)
                    ? null
                    : (conditional.Syntax.GetFirstToken().ValueText, "statement conditional", "a `switch` or `?:` expression"),
                ISwitchOperation choice => HasNoExpression(choice, token) ? null : (choice.Syntax.GetFirstToken().ValueText, "switch statement", "a `switch` expression"),
                ITryOperation { Finally: null, Body: { Operations: [IReturnOperation { ReturnedValue: { } value }] } body, Catches: [{ Filter: null, Handler: var fallback } clause] }
                    when _hasTryLift && (clause.Syntax is CatchClauseSyntax { Declaration: null } || IsSame(clause.ExceptionType, _exception))
                    && ThrowsOnlyByOperator(value) && ReturnsValue(fallback) && CanMoveToLambda(body, clause) && CanMoveToLambda(fallback, clause)
                    => ("try", "result fallback", "`Try.lift` with `Run().IfFail(...)`"),
                _ when ReassignedLocal(operation) is { } local
                    && !EnclosingLoops(operation).Any(loop => loop.Locals.Contains(local, SymbolEqualityComparer.Default) || FindBufferLoop(loop, token)?.State.Contains(local) is true)
                    && !EnclosingOperations(operation).Any(ancestor => ancestor is IConditionalOperation or ISwitchOperation && HasNoExpression(ancestor, token))
                    && !IsSingleAssignment(operation, local, token)
                    && FirstAncestor<IInvocationOperation>(operation, call => IsOneOf(call.TargetMethod, _iterations)
                        && !local.DeclaringSyntaxReferences.Any(declaration => call.Syntax.Span.Contains(declaration.Span))) is null
                    => (local.Name, "reassigned local", "one binding per value, or `with` for a changed copy"),
                _ => null,
            };

        // --- [BRANCHES]

        private bool HasNoExpression(IOperation statement, CancellationToken token)
            => statement switch {
                IConditionalOperation { WhenTrue: var whenTrue, WhenFalse: { } whenFalse } => (AssignedSymbol(whenTrue) is { } target && IsSame(AssignedSymbol(whenFalse), target))
                    || (ReturnsValue(whenTrue) && ReturnsValue(whenFalse)) || (IsActionBranch(whenTrue, token) && IsActionBranch(whenFalse, token)),
                IConditionalOperation { WhenTrue: var whenTrue, WhenFalse: null, Condition: var condition } => AlwaysExits(whenTrue) || IsActionBranch(whenTrue, token)
                    || (OnlyStep(whenTrue) is IInvocationOperation { TargetMethod.ReturnsVoid: true } && EnclosingOperations(statement).OfType<ITryOperation>().Any(attempt
                        => attempt.Finally is { } cleanup && cleanup.Syntax.Span.Contains(statement.Syntax.Span)
                        && Locals(condition).Any(local => attempt.Body.Descendants().Any(step => IsSame(ReassignedLocal(step), local) && ContainingBody(step) == ContainingBody(statement))))),
                ISwitchOperation { Cases: var cases } => cases.Select(static section => section.Body
                        .Where(static step => step is not IBranchOperation { BranchKind: BranchKind.Break }).ToImmutableArray())
                    .ToImmutableArray() is var bodies && bodies.All(static body => body is [var step] && (ReturnsValue(step) || AssignedSymbol(step) is not null))
                    && !bodies.Select(static body => AssignedSymbol(body[0])).Distinct(SymbolEqualityComparer.Default).Skip(1).Any(),
                _ => false,
            };

        private bool IsActionBranch(IOperation branch, CancellationToken token)
            => branch switch {
                IBlockOperation { Operations: var steps } => !steps.IsEmpty && steps.All(step => IsActionBranch(step, token)),
                IUsingOperation { Body: var body } => IsActionBranch(body, token),
                IUsingDeclarationOperation => true,
                IExpressionStatementOperation step => _effects.IsAction(SkipConversions(step.Operation), token) || _effects.IsUnitAction(SkipConversions(step.Operation))
                    || EnclosingLoops(step).Any(loop => FindBufferLoop(loop, token)?.BufferCalls.Contains(step.Operation) is true),
                IConditionalOperation { WhenTrue: var whenTrue, WhenFalse: var whenFalse } => IsActionBranch(whenTrue, token) && (whenFalse is null || IsActionBranch(whenFalse, token)),
                _ => AlwaysExits(branch),
            };

        // --- [BUFFERS]

        private BufferLoop? FindBufferLoop(ILoopOperation loop, CancellationToken token) => _bufferLoops.GetOrCreateValue(ContainingBody(loop)).GetOrAdd(loop, key => CreateBufferLoop(key, token));

        private BufferLoop? CreateBufferLoop(ILoopOperation loop, CancellationToken token) {
            IOperation extent = ContainingBody(loop);
            IForEachLoopOperation? iteration = loop as IForEachLoopOperation;
            ITypeSymbol? collection = iteration is null ? null : SkipConversions(iteration.Collection).Type;
            IOperation? condition = loop switch { IForLoopOperation counted => counted.Condition, IWhileLoopOperation guarded => guarded.Condition, _ => null };
            bool ReadsItem(IOperation operation) => iteration is not null && Locals(operation).Any(local => iteration.Locals.Contains(local, SymbolEqualityComparer.Default));

            ImmutableArray<IOperation> body = [
                .. loop.Body.DescendantsAndSelf().Where(operation => operation is not (IAnonymousFunctionOperation or ILocalFunctionOperation) && ContainingBody(operation) == extent),
            ];
            ImmutableArray<IOperation> statements = [.. body.OfType<IExpressionStatementOperation>().Select(static statement => statement.Operation)];
            ImmutableHashSet<ISymbol> arrays = body.Any(static operation => operation is IArrayElementReferenceOperation) ? _views.OwnedArrays(extent) : [];
            bool IsOwned(IOperation buffer) => Views.IsWritable(buffer.Type) || (Variable(SkipConversions(buffer)) is { } array && arrays.Contains(array));

            ILookup<IOperation, IOperation> writes = (
                from operation in body
                from buffer in _effects.WrittenBuffers(operation, token)
                where operation is IInvocationOperation || IsOwned(buffer)
                select (operation, buffer)).ToLookup(static row => row.operation, static row => row.buffer);
            ImmutableHashSet<ISymbol> streams = [
                with(SymbolEqualityComparer.Default),
                .. writes.Select(static write => write.Key).OfType<IInvocationOperation>().Where(_views.IsStreamRead).Select(static call => call.Instance).OfType<IOperation>()
                    .Select(static stream => Variable(SkipConversions(stream))).OfType<ISymbol>(),
            ];
            ImmutableHashSet<IOperation> bufferCalls = writes.Count is 0 || body.Any(static operation => operation is IBranchOperation { BranchKind: BranchKind.GoTo })
                ? [] : FindBufferCalls(body, statements, writes);
            bool readsView = body.Any(static operation => Views.IndexedView(operation) is not null) || Views.IsView(collection);
            ImmutableHashSet<IOperation> effects = [
                .. writes.Select(static write => write.Key), .. bufferCalls, .. body.OfType<IInvocationOperation>().Where(_views.IsTextWrite),
                .. statements.OfType<IInvocationOperation>().Where(call => (readsView || (IsSame(collection, _sequence) && call.Arguments.Any(argument => ReadsItem(argument.Value))))
                    && _effects.IsAction(call, token)),
            ];
            ImmutableArray<ICompoundAssignmentOperation> totals = Views.IsView(collection)
                ? [
                    .. from sum in body.OfType<ICompoundAssignmentOperation>()
                       where sum.OperatorKind is BinaryOperatorKind.Add && ReassignedLocal(sum) is { } local && (Views.ReadsView(sum.Value) || ReadsItem(sum.Value))
                           && extent.Descendants().OfType<IReturnOperation>().Any(result => result.Syntax.SpanStart > loop.Syntax.SpanStart && ContainingBody(result) == extent
                               && Locals(result).Contains(local, SymbolEqualityComparer.Default))
                       select sum,
                ]
                : [];
            bool scansView = loop is IWhileLoopOperation && condition is not null && Views.ReadsView(condition)
                && body.Select(ReassignedLocal).OfType<ILocalSymbol>().Intersect(Locals(condition), SymbolEqualityComparer.Default).Any();
            ILookup<ISymbol?, IOperation> definitions = (
                from operation in body
                from definition in operation switch {
                    IVariableDeclaratorOperation { Initializer.Value: var value, Symbol: var symbol } => [(Local: symbol, Value: value)],
                    IAssignmentOperation { Target: var target, Value: var value } => TargetElements(target).Select(Variable).OfType<ILocalSymbol>().Select(local => (Local: local, Value: value)),
                    _ => [],
                }
                select definition).ToLookup(static definition => definition.Local, static definition => definition.Value, SymbolEqualityComparer.Default);
            return (!effects.IsEmpty || !totals.IsEmpty || scansView)
                && statements.All(operation => effects.Contains(operation) || _views.IsSeek(operation, streams)
                    || (WrittenTarget(operation) is { } destination && TargetElements(destination).All(target => target is ILocalReferenceOperation { Local.IsRef: false } or IDiscardOperation
                        || (Views.Buffer(target) is { } buffer && IsOwned(buffer)))))
                ? new(
                    [
                        with(SymbolEqualityComparer.Default),
                        .. TraverseBreadthFirst<ILocalSymbol>(effects.Concat(totals).Concat(new[] { condition }.OfType<IOperation>()).SelectMany(Locals),
                            local => definitions[local].SelectMany(Locals), SymbolEqualityComparer.Default),
                    ],
                    bufferCalls)
                : null;
        }

        private ImmutableHashSet<IOperation> FindBufferCalls(
            ImmutableArray<IOperation> body, ImmutableArray<IOperation> statements, ILookup<IOperation, IOperation> writes) {
            ImmutableHashSet<ISymbol> reassigned = [
                with(SymbolEqualityComparer.Default), .. body.Where(static operation => Variable(operation) is not null && IsWrite(operation)).Select(Variable).OfType<ISymbol>(),
            ];
            ILookup<ISymbol?, IOperation> initializers = body.OfType<IVariableDeclaratorOperation>().Where(static declaration => declaration.Initializer is not null)
                .ToLookup(static ISymbol? (declaration) => declaration.Symbol, static declaration => declaration.Initializer!.Value, SymbolEqualityComparer.Default);
            ILookup<ISymbol?, (IOperation Site, IPropertySymbol? Projection)> accesses = (
                from write in writes
                from access in write.Key switch {
                    IInvocationOperation { Parent: IExpressionStatementOperation statement } => write.Select(view => (Site: (IOperation)statement, View: view)),
                    IAssignmentOperation { Value: var value } => value.DescendantsAndSelf()
                        .SelectMany(static read => new[] { Views.IndexedView(read) }.OfType<IOperation>().Select(view => (Site: read, View: view))),
                    _ => [],
                }
                let region = _views.Region(access.View, access.Site is IExpressionStatementOperation, reassigned, initializers)
                where region.Root is not null
                select (region.Root, access.Site, region.Projection))
                .ToLookup(static ISymbol? (row) => row.Root, static (IOperation Site, IPropertySymbol? Projection) (row) => (row.Site, row.Projection), SymbolEqualityComparer.Default);
            return [
                .. from call in statements.OfType<IInvocationOperation>()
                   where call.TargetMethod.ReturnsVoid && !writes.Contains(call) && call.Arguments.Any(argument => Views.IsView(argument.Parameter?.Type)
                       && _views.Region(argument.Value, isWritten: false, reassigned, initializers) is { Root: { } root, Projection: var projection }
                       && accesses[root].Any(access => SymbolEqualityComparer.Default.Equals(access.Projection, projection)
                           && (access.Site is IExpressionStatementOperation producer
                               ? IsFollowedBy(producer, call)
                               : call.TargetMethod.MethodKind is MethodKind.DelegateInvoke && Views.IsWritable(argument.Parameter?.Type) && IsFollowedBy(call.Parent!, access.Site))))
                   select call,
            ];
        }
    }
}
