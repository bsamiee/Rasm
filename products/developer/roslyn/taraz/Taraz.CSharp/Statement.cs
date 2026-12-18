using System.Buffers;
using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Runtime.CompilerServices;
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

    // --- [RULES]

    private sealed record Kernel(ImmutableHashSet<ISymbol> State, ImmutableHashSet<IOperation> Borrowed);

    private sealed record Effects(bool Direct, ImmutableArray<IMethodSymbol> Calls, ImmutableHashSet<int> Outputs);

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? exception = host.Type(typeof(Exception));
        RuntimeSymbols runtime = host.Table(static held => new RuntimeSymbols(held));
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        bool canLift = package.TryLifts.Any(static method => method.IsStatic && !IsInSource(method));
        ConcurrentDictionary<INamedTypeSymbol, RefKind> indexers = new(SymbolEqualityComparer.Default);
        RefKind Indexer(ITypeSymbol? type)
            => type is INamedTypeSymbol { IsRefLikeType: true, OriginalDefinition: var view } && !IsInSource(view)
                ? indexers.GetOrAdd(view, static held => held.GetMembers().OfType<IPropertySymbol>().Where(static member => member.IsIndexer)
                    .Select(static member => member.RefKind).FirstOrDefault(static kind => kind is not RefKind.None))
                : RefKind.None;
        bool View(ITypeSymbol? type) => Indexer(type) is not RefKind.None;
        bool Writable(ITypeSymbol? type) => Indexer(type) is RefKind.Ref;
        INamedTypeSymbol? sequence = host.Type(typeof(ReadOnlySequence<>));
        ImmutableArray<ISymbol> allocate = host.Members("M:System.GC.AllocateUninitializedArray``1(System.Int32,System.Boolean)");
        ISymbol? position = host.Members($"P:{typeof(Stream).FullName}.{nameof(Stream.Position)}").FirstOrDefault();
        ImmutableArray<IMethodSymbol> streamReads = [
            .. host.Members($"O:{typeof(Stream).FullName}.{nameof(Stream.Read)}", "O:System.IO.Stream.ReadAtLeast", "O:System.IO.Stream.ReadExactly").OfType<IMethodSymbol>()
                .Where(method => method.Parameters.Any(parameter => Writable(parameter.Type))),
        ];
        ImmutableArray<IMethodSymbol> transfers = [
            .. host.Members("T:System.Buffers.Binary.BinaryPrimitives", "T:System.Numerics.Tensors.TensorPrimitives", "T:SixLabors.ImageSharp.PixelFormats.PixelOperations`1")
                .OfType<INamedTypeSymbol>().Where(static owner => !IsInSource(owner)).SelectMany(static owner => owner.GetMembers().OfType<IMethodSymbol>())
                .Where(method => method.Parameters.Any(parameter => Writable(parameter.Type))),
            .. streamReads,
        ];
        ImmutableArray<ISymbol> textWriters = host.Members($"O:{typeof(StringBuilder).FullName}.{nameof(StringBuilder.Append)}");
        ImmutableArray<INamedTypeSymbol> spanOwners = [
            .. host.Members("T:CommunityToolkit.HighPerformance.Buffers.SpanOwner`1", "T:CommunityToolkit.HighPerformance.Buffers.MemoryOwner`1")
                .OfType<INamedTypeSymbol>().Where(static type => !IsInSource(type)),
        ];
        ImmutableArray<ISymbol> reshape = host.Members(
            "O:System.Runtime.InteropServices.MemoryMarshal.Cast", "O:System.Runtime.InteropServices.MemoryMarshal.AsBytes",
            "O:CommunityToolkit.HighPerformance.SpanExtensions.AsSpan2D", "O:CommunityToolkit.HighPerformance.ReadOnlySpanExtensions.AsSpan2D");
        ImmutableArray<ISymbol> saveLayers = [.. host.Members("O:SkiaSharp.SKCanvas.SaveLayer").Where(static method => !IsInSource(method))];
        ImmutableArray<IMethodSymbol> asMemory = [
            .. host.Members("T:System.Memory`1", "T:System.ReadOnlyMemory`1").OfType<INamedTypeSymbol>().Where(static type => !IsInSource(type))
                .SelectMany(static type => GetMethods(type, WellKnownMemberNames.ImplicitConversionName)),
        ];
        ConditionalWeakTable<IOperation, ConcurrentDictionary<ILoopOperation, Kernel?>> kernels = new();
        ConcurrentDictionary<IMethodSymbol, Effects> source = new(SymbolEqualityComparer.Default);
        ConcurrentDictionary<IMethodSymbol, bool> effects = new(SymbolEqualityComparer.Default);
        ConditionalWeakTable<IOperation, ImmutableHashSet<ISymbol>> arrays = new();

        IEnumerable<IOperation> Transferred(IInvocationOperation call)
            => call is { Instance: { } instance, TargetMethod: { Name: nameof(Span<>.Fill) or nameof(Span<>.Clear), ContainingType: var filled } } && Writable(filled) ? [instance]
            : IsOneOf(call.TargetMethod, transfers) || (call.TargetMethod is { Name: nameof(Span<>.CopyTo) or nameof(Span<>.TryCopyTo), ContainingType: var copied } && View(copied))
                ? call.Arguments.Where(argument => Writable(argument.Parameter?.Type)).Select(static argument => argument.Value)
            : [];

        IOperation? Indexed(IOperation operation)
            => operation switch {
                IPropertyReferenceOperation { Property.IsIndexer: true, Instance: { } instance } when View(instance.Type) => instance,
                IImplicitIndexerReferenceOperation { Instance: var instance } when View(instance.Type) => instance,
                _ => null,
            };
        IOperation? Storage(IOperation target)
            => SkipConversions(target) switch {
                IArrayElementReferenceOperation element => element.ArrayReference,
                IPropertyReferenceOperation { Property.RefKind: RefKind.Ref } or IImplicitIndexerReferenceOperation { IndexerSymbol: IPropertySymbol { RefKind: RefKind.Ref } } =>
                    Indexed(target) is { } view && Writable(view.Type) ? view : null,
                IPropertyReferenceOperation { Property.ContainingType.IsValueType: true, Instance: { } parent } => Storage(parent),
                IFieldReferenceOperation { Field.ContainingType.IsValueType: true, Instance: { } parent } => Storage(parent),
                ILocalReferenceOperation { Local: { RefKind: RefKind.Ref } local } => FirstAncestor<IForEachLoopOperation>(target,
                    loop => Writable(SkipConversions(loop.Collection).Type) && loop.Locals.Contains(local, SymbolEqualityComparer.Default))?.Collection,
                _ => null,
            };
        bool WritesText(IInvocationOperation call)
            => IsOneOf(call.TargetMethod, textWriters)
                && call.Arguments.Any(static argument => argument.Value is IInterpolatedStringHandlerCreationOperation)
                && call.Descendants().Any(held => Indexed(held) is not null);

        static IEnumerable<IOperation> SourceStatements(IOperation? declared)
            => (declared switch {
                IMethodBodyOperation method => method.BlockBody ?? method.ExpressionBody,
                ILocalFunctionOperation function => function.Body,
                _ => null,
            }) is { } body
                ? from statement in body.Descendants().OfType<IExpressionStatementOperation>()
                  where ContainingBody(statement) == ContainingBody(body)
                  select SkipConversions(statement.Operation)
                : [];

        Effects SourceEffects(IMethodSymbol method, CancellationToken cancellation)
            => source.GetOrAdd(method.OriginalDefinition, held => {
                ImmutableArray<IOperation> statements = [
                    .. from reference in (held.PartialImplementationPart ?? held).DeclaringSyntaxReferences
                       where held.ReturnsVoid && IsNonVirtual(held)
                       from statement in SourceStatements(host.Operation(reference.GetSyntax(cancellation), cancellation))
                       select statement,
                ];
                return new(
                    statements.Any(step => NativeAction(step) || Performs(step)),
                    [.. statements.OfType<IInvocationOperation>().Select(static call => call.TargetMethod.OriginalDefinition)
                        .Where(static called => called.ReturnsVoid && IsInSource(called) && IsNonVirtual(called))],
                    [.. from statement in statements
                       from view in Output(statement)
                       from parameter in Variable(SkipConversions(view)) is IParameterSymbol output ? [output] : Enumerable.Empty<IParameterSymbol>()
                       where IsSame(parameter.ContainingSymbol, held) || IsSame(parameter.ContainingSymbol, held.PartialImplementationPart)
                       select parameter.Ordinal]);
            });
        bool NativeAction(IOperation operation)
            => operation switch {
                IInvocationOperation call => (call.TargetMethod is { MethodKind: MethodKind.Ordinary, ReturnsVoid: true } method && !IsInSource(method))
                    || IsOneOf(call.TargetMethod, saveLayers) || Transferred(call).Any(),
                IConditionalAccessOperation conditional => NativeAction(SkipConversions(conditional.WhenNotNull)),
                ISimpleAssignmentOperation { Target: IDiscardOperation, Value: IInvocationOperation call } => runtime.Imported(call.TargetMethod),
                ISimpleAssignmentOperation { Target: IPropertyReferenceOperation { Property.SetMethod: { } setter } } => !IsInSource(setter),
                _ => false,
            };
        bool Performs(IOperation operation)
            => operation switch {
                IInvocationOperation { TargetMethod: { MethodKind: MethodKind.DelegateInvoke, ReturnsVoid: true } } => true,
                IInvocationOperation { Type: var result } => IsSame(result, package.Unit),
                IConditionalAccessOperation conditional => Performs(SkipConversions(conditional.WhenNotNull)),
                ISimpleAssignmentOperation { Target: IDiscardOperation, Value: var value } => Performs(SkipConversions(value)),
                _ => false,
            };
        bool Acts(IOperation operation, CancellationToken token)
            => NativeAction(operation)
                || (operation is IInvocationOperation call && IsInSource(call.TargetMethod)
                    && effects.GetOrAdd(call.TargetMethod.OriginalDefinition, method => TraverseBreadthFirst<IMethodSymbol>(
                        [method], held => SourceEffects(held, token).Calls, SymbolEqualityComparer.Default).Any(held => SourceEffects(held, token).Direct)));

        IEnumerable<IOperation> Output(IOperation operation) => operation is IInvocationOperation call ? Transferred(call) : Slots(Destination(operation)).Select(Storage).OfType<IOperation>();

        IEnumerable<IOperation> BufferWrites(IOperation operation, CancellationToken token)
            => operation switch {
                IInvocationOperation call when Transferred(call).ToImmutableArray() is { IsEmpty: false } written => written,
                IInvocationOperation call when IsInSource(call.TargetMethod) && call.Arguments.Any(argument => Writable(argument.Parameter?.Type))
                    && SourceEffects(call.TargetMethod, token).Outputs is { Count: > 0 } outputs
                    => call.Arguments.Where(argument => argument.Parameter is { } parameter && Writable(parameter.Type) && outputs.Contains(parameter.Ordinal))
                        .Select(static argument => argument.Value),
                _ => Output(operation),
            };
        ImmutableHashSet<ISymbol> FreshArrays(IOperation extent) {
            ILookup<ISymbol?, ILocalReferenceOperation> uses = extent.Descendants().OfType<ILocalReferenceOperation>()
                .ToLookup(static read => read.Local, SymbolEqualityComparer.Default);
            static IOperation? ValueMember(IOperation operation)
                => operation.Parent switch {
                    IFieldReferenceOperation { Field.ContainingType.IsValueType: true } field when field.Instance == operation => field,
                    IPropertyReferenceOperation { Property.ContainingType.IsValueType: true } property when property.Instance == operation => property,
                    _ => null,
                };
            IOperation? Carrier(IOperation operation)
                => operation.Parent switch {
                    ITupleOperation or IConversionOperation { OperatorMethod: null } or IArgumentOperation or IInvocationOperation or IObjectCreationOperation => operation.Parent,
                    IConversionOperation conversion when IsOneOf(conversion.OperatorMethod, asMemory) => conversion,
                    _ => null,
                };
            bool Contained(ILocalReferenceOperation read)
                => ContainingBody(read) == extent && ExplicitParent(read) switch {
                    IArrayElementReferenceOperation element => Iterate<IOperation>(element, ValueMember).Last() is { } slot
                        && slot.Syntax.Parent is not RefExpressionSyntax && ExplicitParent(slot) is not (IAddressOfOperation or IArgumentOperation { Parameter.RefKind: not RefKind.None }),
                    IPropertyReferenceOperation { Property: { Name: nameof(Array.Length), ContainingType.SpecialType: SpecialType.System_Array } } => true,
                    IArgumentOperation { Parent: IInvocationOperation view } when IsOneOf(view.TargetMethod, runtime.Spans) =>
                        ExplicitParent(view) is IInvocationOperation writer && writer.Instance == view && Transferred(writer).Any(),
                    _ => Iterate<IOperation>(read, Carrier).Last().Parent is IReturnOperation,
                };
            return [with(SymbolEqualityComparer.Default), .. from declared in extent.Descendants().OfType<IVariableDeclaratorOperation>()
                where ContainingBody(declared) == extent && declared.Initializer?.Value is { } value && (SkipConversions(value) switch {
                    IArrayCreationOperation { Type: IArrayTypeSymbol { Rank: 1 } } => true,
                    IInvocationOperation { TargetMethod: var allocator } => IsOneOf(allocator, allocate) || (allocator.Name is nameof(Span<>.ToArray) && View(allocator.ContainingType)),
                    _ => false,
                }) && uses[declared.Symbol].All(Contained)
                select (ISymbol)declared.Symbol];
        }

        static IEnumerable<(ILocalSymbol Local, IOperation Value)> Definitions(IOperation operation)
            => operation switch {
                IVariableDeclaratorOperation { Initializer.Value: { } value } declared => [(declared.Symbol, value)],
                IAssignmentOperation assignment => Slots(assignment.Target).Select(Variable).OfType<ILocalSymbol>().Select(local => (local, assignment.Value)),
                _ => [],
            };

        Kernel? Analyze(ILoopOperation loop, CancellationToken token) {
            IOperation extent = ContainingBody(loop);
            ImmutableArray<IOperation> body = [.. loop.Body.DescendantsAndSelf()
                .Where(held => held is not (IAnonymousFunctionOperation or ILocalFunctionOperation) && ContainingBody(held) == extent)];
            ImmutableArray<IOperation> statements = [.. body.OfType<IExpressionStatementOperation>().Select(static statement => statement.Operation)];
            ImmutableHashSet<ISymbol> fresh = body.Any(static held => held is IArrayElementReferenceOperation) ? arrays.GetValue(extent, FreshArrays) : [];
            bool Owns(IOperation buffer) => Writable(buffer.Type) || (Variable(SkipConversions(buffer)) is { } array && fresh.Contains(array));
            bool Reads(IOperation value) => value.DescendantsAndSelf().Any(held => Indexed(held) is not null);
            bool reads = body.Any(held => Indexed(held) is not null)
                || (loop is IForEachLoopOperation each && View(SkipConversions(each.Collection).Type));
            ILookup<IOperation, IOperation> writes = (from operation in body
                                                      from buffer in BufferWrites(operation, token)
                                                      where operation is IInvocationOperation || Owns(buffer)
                                                      select (operation, buffer)).ToLookup(static row => row.operation, static row => row.buffer);
            ImmutableHashSet<IOperation> text = [.. body.OfType<IInvocationOperation>().Where(WritesText)];
            ImmutableHashSet<ISymbol> streams = writes.Select(static row => row.Key).OfType<IInvocationOperation>()
                .Where(call => IsOneOf(call.TargetMethod, streamReads)).Select(static call => call.Instance is { } receiver ? Variable(SkipConversions(receiver)) : null)
                .OfType<ISymbol>().ToImmutableHashSet(SymbolEqualityComparer.Default);
            bool Seeks(IOperation operation)
                => operation is ISimpleAssignmentOperation { Target: IPropertyReferenceOperation { Property: var property, Instance: { } receiver } }
                    && OverriddenMembersAndSelf(property).Any(member => IsSame(member, position)) && Variable(SkipConversions(receiver)) is { } owner && streams.Contains(owner);
            ImmutableHashSet<IOperation> borrowed = writes.Count is 0 || body.Any(static held => held is IBranchOperation { BranchKind: BranchKind.GoTo })
                ? [] : Borrowed(body, statements, writes);
            ImmutableHashSet<IOperation> actions = [.. statements.OfType<IInvocationOperation>().Where(call =>
                (reads || (loop is IForEachLoopOperation each && IsSame(SkipConversions(each.Collection).Type, sequence)
                    && call.Arguments.SelectMany(static argument => Locals(argument.Value)).Any(local => each.Locals.Contains(local, SymbolEqualityComparer.Default))))
                && Acts(call, token))];
            ImmutableArray<ICompoundAssignmentOperation> totals = loop is IForEachLoopOperation iterated && View(SkipConversions(iterated.Collection).Type)
                ? [.. from step in body.OfType<ICompoundAssignmentOperation>()
                   where step.OperatorKind is BinaryOperatorKind.Add && Reassigned(step) is { } local
                       && (Reads(step.Value) || Locals(step.Value).Any(input => iterated.Locals.Contains(input, SymbolEqualityComparer.Default)))
                       && extent.Descendants().OfType<IReturnOperation>().Any(result => result.Syntax.SpanStart > loop.Syntax.SpanStart && ContainingBody(result) == extent
                           && Locals(result).Contains(local, SymbolEqualityComparer.Default))
                   select step]
                : [];
            IOperation? test = loop switch { IForLoopOperation counted => counted.Condition, IWhileLoopOperation guarded => guarded.Condition, _ => null };
            bool scanning = loop is IWhileLoopOperation && test is not null && Reads(test)
                && body.Select(Reassigned).OfType<ILocalSymbol>().Intersect(Locals(test), SymbolEqualityComparer.Default).Any();
            return (writes.Count > 0 || !totals.IsEmpty || !text.IsEmpty || !actions.IsEmpty || scanning)
                && statements.All(operation => writes.Contains(operation) || borrowed.Contains(operation) || text.Contains(operation) || actions.Contains(operation)
                    || Seeks(operation)
                    || (Destination(operation) is { } destination && Slots(destination).All(target => target is ILocalReferenceOperation { Local.IsRef: false } or IDiscardOperation
                        || (Storage(target) is { } buffer && Owns(buffer)))))
                ? new Kernel(State(), borrowed)
                : null;

            ImmutableHashSet<ISymbol> State() {
                ILookup<ISymbol?, IOperation> definitions = body.SelectMany(Definitions)
                    .ToLookup(static row => row.Local, static row => row.Value, SymbolEqualityComparer.Default);
                return TraverseBreadthFirst<ILocalSymbol>(
                        writes.Select(static row => row.Key).Concat(totals).Concat(text).Concat(actions).Concat(borrowed).Concat(test is null ? [] : [test]).SelectMany(Locals),
                        local => definitions[local].SelectMany(Locals), SymbolEqualityComparer.Default)
                    .ToImmutableHashSet<ISymbol>(SymbolEqualityComparer.Default);
            }
        }

        ImmutableHashSet<IOperation> Borrowed(ImmutableArray<IOperation> body, ImmutableArray<IOperation> statements, ILookup<IOperation, IOperation> writes) {
            ImmutableArray<IInvocationOperation> calls = [.. statements.OfType<IInvocationOperation>().Where(call => call.TargetMethod.ReturnsVoid && !writes.Contains(call)
                && call.Arguments.Any(argument => View(argument.Parameter?.Type)))];
            if (calls.IsEmpty)
                return [];

            ImmutableHashSet<ISymbol> rebound = body.Where(static held => Variable(held) is not null && IsWrite(held)).Select(Variable).OfType<ISymbol>()
                .ToImmutableHashSet(SymbolEqualityComparer.Default);
            ILookup<ISymbol?, IOperation> aliases = body.OfType<IVariableDeclaratorOperation>().Where(static declaration => declaration.Initializer is not null)
                .ToLookup(static ISymbol? (declaration) => declaration.Symbol, static declaration => declaration.Initializer!.Value, SymbolEqualityComparer.Default);
            (ISymbol? Root, IPropertySymbol? Projection) Region(IOperation value, bool destination)
                => SkipConversions(value) switch {
                    IPropertyReferenceOperation { Property: var property, Instance: { } instance } when IsOneOf(property.ContainingType, spanOwners)
                        && Variable(SkipConversions(instance)) is { } owner && !rebound.Contains(owner) => (owner, property),
                    IConversionOperation { OperatorMethod: { Name: WellKnownMemberNames.ImplicitConversionName, ContainingType: var converter }, Operand: var converted } when View(converter)
                        => Region(converted, destination),
                    IInvocationOperation { TargetMethod: var shaped } call
                        when (IsOneOf(shaped, reshape) || (destination && shaped.Name is "GetColumn" && Writable(shaped.ContainingType))) && Receiver(call) is { } receiver
                        => Region(receiver, destination),
                    ILocalReferenceOperation local when !rebound.Contains(local.Local) && aliases[local.Local].FirstOrDefault() is { } initial
                        && initial.Syntax.Span.End < local.Syntax.SpanStart && Region(initial, destination) is { Root: not null } root => root,
                    var variable when Variable(variable) is { } symbol && !rebound.Contains(symbol) => (symbol, null),
                    _ => default,
                };
            ILookup<ISymbol?, (IOperation Site, IPropertySymbol? Projection)> accesses = writes.SelectMany(write => write.Key switch {
                IInvocationOperation { Parent: IExpressionStatementOperation site } => write.Select(view => (Site: (IOperation)site, View: view)),
                IAssignmentOperation { Value: var value } =>
                    from operation in value.DescendantsAndSelf()
                    let view = Indexed(operation)
                    where view is not null
                    select (Site: operation, View: view),
                _ => [],
            })
                .Select(access => (access.Site, Region: Region(access.View, destination: access.Site is IExpressionStatementOperation)))
                .Where(static row => row.Region.Root is not null)
                .ToLookup(static row => row.Region.Root, static row => (row.Site, row.Region.Projection), SymbolEqualityComparer.Default);
            return [.. from call in calls
                       where call.Arguments.Any(argument => View(argument.Parameter?.Type)
                           && Region(argument.Value, destination: false) is { Root: { } root, Projection: var projection }
                           && accesses[root].Any(access => SymbolEqualityComparer.Default.Equals(access.Projection, projection)
                               && (access.Site is IExpressionStatementOperation before
                               ? Precedes(before, call)
                               : call.TargetMethod.MethodKind is MethodKind.DelegateInvoke && Writable(argument.Parameter?.Type) && Precedes(call.Parent!, access.Site))))
                       select call];
        }

        Kernel? Within(ILoopOperation loop, CancellationToken token) => kernels.GetOrCreateValue(ContainingBody(loop)).GetOrAdd(loop, held => Analyze(held, token));
        bool Branch(IOperation branch, CancellationToken token)
            => branch switch {
                IBlockOperation body => !body.Operations.IsEmpty && body.Operations.All(step => Branch(step, token)),
                IUsingOperation { Body: var scope } => Branch(scope, token),
                IUsingDeclarationOperation => true,
                IExpressionStatementOperation step => Acts(SkipConversions(step.Operation), token) || Performs(SkipConversions(step.Operation))
                    || Loops(step).Any(loop => Within(loop, token)?.Borrowed.Contains(step.Operation) is true),
                IConditionalOperation { WhenTrue: var yes, WhenFalse: var no } => Branch(yes, token) && (no is null || Branch(no, token)),
                _ => AlwaysExits(branch),
            };
        bool Shaped(IOperation statement, CancellationToken token)
            => statement switch {
                IConditionalOperation { WhenTrue: var yes, WhenFalse: { } no } =>
                    (Assigned(Single(yes)) is { } target && IsSame(Assigned(Single(no)), target)) || (Returned(yes) && Returned(no)) || (Branch(yes, token) && Branch(no, token)),
                IConditionalOperation { WhenTrue: var yes, WhenFalse: null } conditional => AlwaysExits(yes) || Branch(yes, token)
                    || (Single(yes) is IInvocationOperation { TargetMethod.ReturnsVoid: true } && EnclosingOperations(conditional).OfType<ITryOperation>().Any(attempt =>
                        attempt.Finally is { } cleanup && cleanup.Syntax.Span.Contains(conditional.Syntax.Span)
                        && Locals(conditional.Condition).Any(local => attempt.Body.Descendants().Any(step => IsSame(Reassigned(step), local) && ContainingBody(step) == ContainingBody(conditional))))),
                ISwitchOperation { Cases: var cases } => cases.Select(static section => section.Body
                        .Where(static step => step is not IBranchOperation { BranchKind: BranchKind.Break }).ToImmutableArray())
                    .ToImmutableArray() is var bodies && bodies.All(static body => body is [var only] && (Returned(only) || Assigned(Single(only)) is not null))
                    && !bodies.Select(static body => Assigned(Single(body[0]))).Distinct(SymbolEqualityComparer.Default).Skip(1).Any(),
                _ => false,
            };
        return [new AnalyzerAction.Operation(
            [
                OperationKind.Loop, OperationKind.Conditional, OperationKind.Switch, OperationKind.Try, OperationKind.SimpleAssignment, OperationKind.CompoundAssignment,
                OperationKind.Increment, OperationKind.Decrement, OperationKind.CoalesceAssignment,
            ],
            (operation, analysis) => {
                if ((operation switch {
                    ILoopOperation loop when Within(loop, analysis.CancellationToken) is null && !(Hosted(analysis.ContainingSymbol) && Acting(loop.Body)) =>
                        (Head: loop.Syntax.GetFirstToken().ValueText, Kind: "loop", Form: "a query or `Fold`"),
                    IConditionalOperation { Type: null } conditional when conditional.Parent is not IConditionalOperation { WhenFalse: var later } || later != conditional =>
                        Shaped(conditional, analysis.CancellationToken) || (conditional.WhenFalse is null && Hosted(analysis.ContainingSymbol) && Acting(conditional.WhenTrue))
                            ? default
                            : (Head: conditional.Syntax.GetFirstToken().ValueText, Kind: "statement conditional", Form: "a `switch` or `?:` expression"),
                    ISwitchOperation switched when !Shaped(switched, analysis.CancellationToken) =>
                        (Head: switched.Syntax.GetFirstToken().ValueText, Kind: "switch statement", Form: "a `switch` expression"),
                    ITryOperation { Finally: null, Body: { Operations: [IReturnOperation { ReturnedValue: { } value }] } body,
                        Catches: [{ Filter: null, Handler: var fallback } clause] } when canLift
                        && (clause.Syntax is CatchClauseSyntax { Declaration: null } || IsSame(clause.ExceptionType, exception))
                        && Traps(value) && Returned(fallback) && Liftable(body, clause) && Liftable(fallback, clause) =>
                        (Head: "try", Kind: "result fallback", Form: "`Try.lift` with `Run().IfFail(...)`"),
                    _ when Reassigned(operation) is { } local
                        && !Loops(operation).Any(loop => loop.Locals.Contains(local, SymbolEqualityComparer.Default)
                            || Within(loop, analysis.CancellationToken)?.State.Contains(local) is true)
                        && !EnclosingOperations(operation).Any(held => held is IConditionalOperation or ISwitchOperation && Shaped(held, analysis.CancellationToken))
                        && !SingleAssignment(operation, local, analysis.CancellationToken) =>
                        (Head: local.Name, Kind: "reassigned local", Form: "one binding per value, or `with` for a changed copy"),
                    _ => default,
                }) is { Head: { } head, Kind: var kind, Form: var form })
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.Statement, operation.Syntax.GetFirstToken().GetLocation(), head, kind, form));
            })];
    }

    // --- [SCOPES]

    private static IEnumerable<IOperation> EnclosingOperations(IOperation operation)
        => Iterate(operation.Parent, static held => held.Parent).TakeWhile(static held => held is not (IAnonymousFunctionOperation or ILocalFunctionOperation));

    private static IEnumerable<ILoopOperation> Loops(IOperation operation) => EnclosingOperations(operation).OfType<ILoopOperation>();

    private static bool Precedes(IOperation first, IOperation last)
        => Iterate(first, static held => held.Parent switch {
            ILoopOperation loop => loop,
            IBlockOperation { Parent: ILoopOperation loop } => loop,
            _ => null,
        }).Any(producer => EnclosingOperations(last).Any(consumer =>
            consumer.Parent is IBlockOperation block && block == producer.Parent && consumer.Syntax.SpanStart > producer.Syntax.SpanStart));

    private static bool SingleAssignment(IOperation operation, ILocalSymbol local, CancellationToken token)
        => operation is ISimpleAssignmentOperation && !Loops(operation).Any() && ContainingBody(operation) is { } extent
        && local.DeclaringSyntaxReferences is [var declaration] && extent.Syntax.Span.Contains(declaration.Span)
        && (declaration.GetSyntax(token) is VariableDeclaratorSyntax { Initializer: null }
            || EnclosingOperations(operation).OfType<ITryOperation>().Any(attempt => attempt.Finally is { } cleanup
                && attempt.Body.Syntax.Span.Contains(operation.Syntax.Span) && Locals(cleanup).Contains(local, SymbolEqualityComparer.Default)))
        && !extent.Descendants().Any(held => held is IBranchOperation { BranchKind: BranchKind.GoTo }
            || (held is ILocalReferenceOperation read && read.Parent != operation && IsSame(read.Local, local) && IsWrite(read)));

    private static bool Hosted(ISymbol owner)
        => owner is IMethodSymbol { ReturnsVoid: true } method && !method.ContainingType.IsAnonymousType && OverridesOrImplements(method, static held => !IsInSource(held));

    private static bool Acting(IOperation body) => Single(body) is IInvocationOperation { TargetMethod.ReturnsVoid: true };

    // --- [OPERATIONS]

    private static IEnumerable<IOperation> Slots(IOperation? target)
        => target switch {
            ITupleOperation tuple => tuple.Elements.SelectMany(Slots),
            IDeclarationExpressionOperation declared => Slots(declared.Expression),
            null => [],
            _ => [target],
        };

    private static IOperation? Destination(IOperation operation)
        => operation switch {
            IAssignmentOperation assignment => assignment.Target,
            IIncrementOrDecrementOperation change => change.Target,
            _ => null,
        };

    private static ILocalSymbol? Reassigned(IOperation operation)
        => Destination(operation) is ILocalReferenceOperation { IsDeclaration: false, Local: { IsRef: false, IsConst: false } local } ? local : null;

    private static IEnumerable<ILocalSymbol> Locals(IOperation operation) => operation.DescendantsAndSelf().OfType<ILocalReferenceOperation>().Select(static read => read.Local);

    private static IOperation? Single(IOperation? operation)
        => operation switch {
            IBlockOperation block => SingleOperation(block),
            IExpressionStatementOperation statement => SkipConversions(statement.Operation),
            _ => operation,
        };

    private static ISymbol? Assigned(IOperation? operation)
        => operation is IAssignmentOperation { Target: var target } ? TargetSymbol(SkipConversions(target)) ?? Variable(SkipConversions(target)) : null;

    private static bool Returned(IOperation? operation) => (operation is IBlockOperation { Operations: [var step] } ? step : operation) is IReturnOperation { ReturnedValue: not null };

    private static bool Liftable(IBlockOperation body, ICatchClauseOperation clause)
        => !body.Descendants().Any(held => held switch {
            IAwaitOperation or IThrowOperation or IAddressOfOperation or IInvalidOperation => true,
            IReturnOperation { Syntax: ReturnStatementSyntax { Expression: RefExpressionSyntax } } => true,
            IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance, Type.IsValueType: true } => true,
            IParameterReferenceOperation { Parameter.RefKind: not RefKind.None } or ILocalReferenceOperation { Local.IsRef: true } => true,
            ILocalReferenceOperation local when clause.Locals.Contains(local.Local, SymbolEqualityComparer.Default) => true,
            _ => held.Type is { IsRefLikeType: true } or { TypeKind: TypeKind.Pointer or TypeKind.FunctionPointer or TypeKind.Dynamic }
                or ITypeParameterSymbol { AllowsRefLikeType: true },
        });

    private static bool Traps(IOperation value)
        => value.DescendantsAndSelf().ToImmutableArray() is var steps
        && steps.All(static held => held is IArrayElementReferenceOperation or ILocalReferenceOperation or IParameterReferenceOperation
            or ILiteralOperation or IParenthesizedOperation or IConversionOperation { OperatorMethod: null }
            or IBinaryOperation { OperatorMethod: null } or IUnaryOperation { OperatorMethod: null })
        && steps.Any(static held => held is IArrayElementReferenceOperation or IConversionOperation { IsChecked: true }
            or IUnaryOperation { IsChecked: true } or IBinaryOperation { IsChecked: true }
            or IBinaryOperation {
                OperatorKind: BinaryOperatorKind.Divide or BinaryOperatorKind.Remainder,
                Type.SpecialType: SpecialType.System_Int32 or SpecialType.System_UInt32 or SpecialType.System_Int64
                    or SpecialType.System_UInt64 or SpecialType.System_IntPtr or SpecialType.System_UIntPtr,
            });
}
