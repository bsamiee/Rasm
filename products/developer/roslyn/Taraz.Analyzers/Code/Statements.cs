using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using System.Text;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class StatementAnalyzer() : RuleAnalyzer(Descriptors.Statement) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        ImmutableArray<INamedTypeSymbol> writable = [.. types.Present("System.Span`1", "System.Numerics.Tensors.TensorSpan`1", "CommunityToolkit.HighPerformance.Span2D`1", "CommunityToolkit.HighPerformance.Enumerables.RefEnumerable`1").Where(static type => !Sourced(type))];
        ImmutableArray<INamedTypeSymbol> views = [.. writable, .. types.Present("System.ReadOnlySpan`1", "System.Numerics.Tensors.ReadOnlyTensorSpan`1", "CommunityToolkit.HighPerformance.ReadOnlySpan2D`1", "CommunityToolkit.HighPerformance.Enumerables.ReadOnlyRefEnumerable`1").Where(static type => !Sourced(type))];
        ImmutableArray<ISymbol> allocate = [.. Declared(compilation, "M:System.GC.AllocateUninitializedArray``1(System.Int32,System.Boolean)"),
            .. views.SelectMany(static view => Members(view, nameof(Span<>.ToArray)))];
        INamedTypeSymbol? stream = types.Resolved(typeof(Stream));
        ISymbol? position = stream?.GetMembers(nameof(Stream.Position)).FirstOrDefault();
        ImmutableArray<IMethodSymbol> streamReads = [.. Members(stream, nameof(Stream.Read), "ReadAtLeast", "ReadExactly")
            .Where(method => !Sourced(method) && method.Parameters.Any(parameter => Among(parameter.Type, writable)))];
        ImmutableArray<IMethodSymbol> transfers = [
            .. views.SelectMany(static view => Members(view, nameof(Span<>.CopyTo), nameof(Span<>.TryCopyTo))),
            .. types.Present("System.Buffers.Binary.BinaryPrimitives", "System.Numerics.Tensors.TensorPrimitives", "SixLabors.ImageSharp.PixelFormats.PixelOperations`1")
                .Where(static owner => !Sourced(owner)).SelectMany(static owner => owner.GetMembers().OfType<IMethodSymbol>()).Where(method => method.Parameters.Any(parameter => Among(parameter.Type, writable))),
            .. streamReads,
        ];
        ImmutableArray<IMethodSymbol> inPlace = [.. writable.SelectMany(static view => Members(view, nameof(Span<>.Fill), nameof(Span<>.Clear)))];
        ImmutableArray<IMethodSymbol> textWriters = Members(types.Resolved(typeof(StringBuilder)), nameof(StringBuilder.Append));
        ImmutableArray<INamedTypeSymbol> spanOwners = [.. types.Present("CommunityToolkit.HighPerformance.Buffers.SpanOwner`1", "CommunityToolkit.HighPerformance.Buffers.MemoryOwner`1")
            .Where(static type => !Sourced(type))];
        ImmutableArray<IMethodSymbol> reshape = [
            .. Members(types.GetOrCreateTypeByMetadataName("System.Runtime.InteropServices.MemoryMarshal"), "Cast", "AsBytes"),
            .. Members(types.GetOrCreateTypeByMetadataName("CommunityToolkit.HighPerformance.SpanExtensions"), "AsSpan2D"),
            .. Members(types.GetOrCreateTypeByMetadataName("CommunityToolkit.HighPerformance.ReadOnlySpanExtensions"), "AsSpan2D"),
        ];
        ImmutableArray<IMethodSymbol> columns = [.. writable.SelectMany(static view => Members(view, "GetColumn"))];
        ImmutableArray<IMethodSymbol> viewConversions = [.. views.SelectMany(static view => Members(view, WellKnownMemberNames.ImplicitConversionName))];
        ImmutableArray<IMethodSymbol> statements = [.. Members(types.GetOrCreateTypeByMetadataName("SkiaSharp.SKCanvas"), "SaveLayer")
            .Where(static method => !Sourced(method))];
        INamedTypeSymbol? imported = types.GetOrCreateTypeByMetadataName("System.Runtime.InteropServices.LibraryImportAttribute");
        ImmutableArray<IMethodSymbol> asSpan = Members(types.Resolved(typeof(MemoryExtensions)), nameof(MemoryExtensions.AsSpan));
        ImmutableArray<IMethodSymbol> asMemory = [.. types.Present("System.Memory`1", "System.ReadOnlyMemory`1")
            .Where(static type => !Sourced(type)).SelectMany(static type => Members(type, WellKnownMemberNames.ImplicitConversionName))];
        ConcurrentDictionary<ILoopOperation, (bool Required, ImmutableHashSet<ISymbol> State, ImmutableHashSet<IOperation> Uses)> kernels = [];
        ConcurrentDictionary<IMethodSymbol, ImmutableArray<IOperation>> sourceEffects = new(SymbolEqualityComparer.Default);
        ConcurrentDictionary<IMethodSymbol, bool> nativeEffects = new(SymbolEqualityComparer.Default);
        ConditionalWeakTable<IOperation, ImmutableHashSet<ISymbol>> arrays = new();

        static bool Hosted(ISymbol owner) =>
            owner is IMethodSymbol { ReturnsVoid: true } method
            && (Overridden(method).Skip(1).Any(static held => !Sourced(held))
                || method.ExplicitInterfaceImplementations.Any(static held => !Sourced(held))
                || method.ContainingType.AllInterfaces.SelectMany(static held => held.GetMembers()).Any(held => !Sourced(held) && Implements(method, held)));

        static IEnumerable<IOperation> Destinations(IOperation target) => target switch {
            ITupleOperation tuple => tuple.Elements.SelectMany(Destinations),
            IDeclarationExpressionOperation declared => Destinations(declared.Expression),
            _ => [target],
        };
        IEnumerable<IOperation> NativeDestinations(IInvocationOperation call) => call switch {
            { Instance: { } instance } when Among(call.TargetMethod, inPlace) => [instance],
            _ when Among(call.TargetMethod, transfers) => call.Arguments.Where(argument => Among(argument.Parameter?.Type, writable)).Select(static argument => argument.Value),
            _ => [],
        };
        static bool Scoped(IOperation held, IOperation extent) => held is not (IAnonymousFunctionOperation or ILocalFunctionOperation) && Extent(held) == extent;
        static bool Defined(IMethodSymbol method) => method is { ReturnsVoid: true, IsAbstract: false, DeclaringSyntaxReferences.Length: > 0 }
            && ((!method.IsVirtual && !method.IsOverride) || method.IsSealed || method.ContainingType.IsSealed);
        static bool InModel(IMethodSymbol method, SemanticModel model) => method.DeclaringSyntaxReferences.Any(reference => reference.SyntaxTree == model.SyntaxTree);
        ImmutableArray<IOperation> SourceEffects(IMethodSymbol method, SemanticModel model, CancellationToken token) =>
            InModel(method, model) ? sourceEffects.GetOrAdd(method.OriginalDefinition, held => [
                .. from reference in held.DeclaringSyntaxReferences
                   where reference.SyntaxTree == model.SyntaxTree
                   let syntax = reference.GetSyntax(token)
                   let block = syntax switch {
                       MethodDeclarationSyntax declaration => (SyntaxNode?)declaration.Body ?? declaration.ExpressionBody?.Expression,
                       LocalFunctionStatementSyntax declaration => (SyntaxNode?)declaration.Body ?? declaration.ExpressionBody?.Expression,
                       _ => null,
                   }
                   where block is not null
                   let operation = model.GetOperation(block, token)
                   where operation is not null
                   let extent = Extent(operation)
                   from statement in operation.DescendantsAndSelf()
                   where Scoped(statement, extent)
                   from expression in statement switch {
                       IExpressionStatementOperation effect => new[] { effect.Operation },
                       _ when statement == operation && block is ExpressionSyntax => [statement],
                       _ => [],
                   }
                   select Stripped(expression),
            ]) : [];
        bool NativeEffect(IOperation operation) => operation switch {
            IInvocationOperation call =>
                (call.TargetMethod is { MethodKind: MethodKind.Ordinary, ReturnsVoid: true } method && !Sourced(method)) || Among(call.TargetMethod, statements) || NativeDestinations(call).Any(),
            IConditionalAccessOperation conditional => NativeEffect(Stripped(conditional.WhenNotNull)),
            ISimpleAssignmentOperation { Target: IDiscardOperation, Value: IInvocationOperation call } =>
                call.TargetMethod.GetDllImportData() is not null || Marked(call.TargetMethod, imported) is not null,
            ISimpleAssignmentOperation { Target: IPropertyReferenceOperation { Property.SetMethod: { } setter } } => !Sourced(setter),
            _ => false,
        };
        bool Effect(IOperation operation, CancellationToken token) =>
            NativeEffect(operation)
            || (operation is IInvocationOperation { SemanticModel: { } model } call && Defined(call.TargetMethod) && InModel(call.TargetMethod, model)
                && nativeEffects.GetOrAdd(call.TargetMethod.OriginalDefinition, held =>
                ControlFlow.Trace([held], (IMethodSymbol method) => {
                    ImmutableArray<IOperation> actions = SourceEffects(method, model, token);
                    return (actions.OfType<IInvocationOperation>().Select(static effect => effect.TargetMethod).Where(Defined).Select(static target => target.OriginalDefinition),
                        actions.Where(NativeEffect).Take(1));
                }, depthFirst: false, token).Any()));
        ImmutableHashSet<ISymbol> FreshArrays(IOperation extent) {
            ILookup<ISymbol?, ILocalReferenceOperation> reads = extent.Descendants().OfType<ILocalReferenceOperation>().ToLookup(static read => read.Local, SymbolEqualityComparer.Default);
            return extent.Descendants().OfType<IVariableDeclaratorOperation>()
                .Where(declared => Extent(declared) == extent && declared.Initializer?.Value is { } value
                    && (Stripped(value) switch {
                        IArrayCreationOperation { Type: IArrayTypeSymbol { Rank: 1 } } => true,
                        IInvocationOperation call => Among(call.TargetMethod, allocate),
                        _ => false,
                    })
                    && reads[declared.Symbol].All(read => Extent(read) == extent && (Consumer(read) switch {
                        IArrayElementReferenceOperation element => Chain(element,
                            static (IOperation held) => held.Parent switch {
                                IFieldReferenceOperation { Field.ContainingType.IsValueType: true } field when field.Instance == held => field,
                                IPropertyReferenceOperation { Property.ContainingType.IsValueType: true } property when property.Instance == held => property,
                                _ => null,
                            })
                            .Last() is { } slot && slot.Syntax.Parent is not RefExpressionSyntax
                            && Consumer(slot) is not (IAddressOfOperation or IArgumentOperation { Parameter.RefKind: not RefKind.None }),
                        IPropertyReferenceOperation { Property: { Name: nameof(Array.Length), ContainingType.SpecialType: SpecialType.System_Array } } => true,
                        IArgumentOperation { Parent: IInvocationOperation view } when Among(view.TargetMethod, asSpan) =>
                            Consumer(view) is IInvocationOperation writer && writer.Instance == view && NativeDestinations(writer).Any(),
                        _ => Chain<IOperation>(read, held => held.Parent switch {
                            ITupleOperation or IConversionOperation { OperatorMethod: null } or IArgumentOperation or IInvocationOperation or IObjectCreationOperation => held.Parent,
                            IConversionOperation conversion when Among(conversion.OperatorMethod, asMemory) => conversion,
                            _ => null,
                        })
                            .Last().Parent is IReturnOperation,
                    })))
                .Select(static declared => (ISymbol)declared.Symbol).ToImmutableHashSet(SymbolEqualityComparer.Default);
        }
        static IOperation? Destination(IOperation operation) => operation switch {
            IAssignmentOperation assignment => assignment.Target,
            IIncrementOrDecrementOperation step => step.Target,
            _ => null,
        };
        IOperation? Backing(IOperation target) => Stripped(target) switch {
            IArrayElementReferenceOperation element => element.ArrayReference,
            IPropertyReferenceOperation { Property.RefKind: RefKind.Ref, Instance: { } view } when Among(view.Type, writable) => view,
            IImplicitIndexerReferenceOperation { IndexerSymbol: IPropertySymbol { RefKind: RefKind.Ref }, Instance: var view } when Among(view.Type, writable) => view,
            IPropertyReferenceOperation { Property.ContainingType.IsValueType: true, Instance: { } parent } => Backing(parent),
            IFieldReferenceOperation { Field.ContainingType.IsValueType: true, Instance: { } parent } => Backing(parent),
            ILocalReferenceOperation { Local: { RefKind: RefKind.Ref } local } => Ancestor<IForEachLoopOperation>(target, loop =>
                Among(Stripped(loop.Collection).Type, writable) && loop.Locals.Contains(local, SymbolEqualityComparer.Default))?.Collection,
            _ => null,
        };
        bool Storage(IOperation target, ImmutableHashSet<ISymbol> fresh) => Backing(target) is { } buffer
            && (Among(Stripped(buffer).Type, writable) || (Variable(Stripped(buffer)) is { } array && fresh.Contains(array)));
        bool BufferCall(IInvocationOperation call, CancellationToken token) => NativeDestinations(call).Any()
            || (call.SemanticModel is { } model && Defined(call.TargetMethod) && call.Arguments.Any(argument => Among(argument.Parameter?.Type, writable)
                && SourceEffects(call.TargetMethod, model, token).Any(action => (action is IInvocationOperation invocation
                    ? NativeDestinations(invocation)
                    : Destination(action) is { } target ? Destinations(target).Select(Backing).OfType<IOperation>() : [])
                .Any(view => Variable(Stripped(view)) is IParameterSymbol parameter && Same(parameter, argument.Parameter)))));
        static IEnumerable<ILocalSymbol> Locals(IOperation operation) => operation.DescendantsAndSelf().OfType<ILocalReferenceOperation>().Select(static read => read.Local);
        IOperation? IndexedView(IOperation held) => held switch {
            IPropertyReferenceOperation { Property.IsIndexer: true, Instance: { } view } when Among(view.Type, views) => view,
            IImplicitIndexerReferenceOperation { Instance: var view } when Among(view.Type, views) => view,
            _ => null,
        };
        bool ReadsView(IOperation operation) => operation.DescendantsAndSelf().Any(held => IndexedView(held) is not null);
        bool TextWrite(IInvocationOperation call) => Among(call.TargetMethod, textWriters)
            && call.Arguments.Any(static argument => argument.Value is IInterpolatedStringHandlerCreationOperation) && ReadsView(call);
        (bool Required, ImmutableHashSet<ISymbol> State, ImmutableHashSet<IOperation> Uses) Kernel(ILoopOperation loop, CancellationToken token) {
            IOperation extent = Extent(loop);
            ImmutableArray<IOperation> body = [.. loop.Body.DescendantsAndSelf().Where(held => Scoped(held, extent))];
            ImmutableHashSet<ISymbol> fresh = body.Any(static held => held is IArrayElementReferenceOperation) ? arrays.GetValue(extent, FreshArrays) : [];
            bool readsView = body.Any(held => IndexedView(held) is not null) || (loop is IForEachLoopOperation each && Stripped(each.Collection).Type is { IsRefLikeType: true });
            ImmutableArray<ICompoundAssignmentOperation> totals = loop is IForEachLoopOperation iterated && Among(Stripped(iterated.Collection).Type, views)
                ? [.. body.OfType<ICompoundAssignmentOperation>().Where(step => step.OperatorKind is BinaryOperatorKind.Add
                    && Reassigned(step) is { } local && (ReadsView(step.Value) || Locals(step.Value).Any(input => iterated.Locals.Contains(input, SymbolEqualityComparer.Default)))
                    && extent.Descendants().OfType<IReturnOperation>().Any(result => result.Syntax.SpanStart > loop.Syntax.SpanStart
                        && Scoped(result, extent) && Locals(result).Contains(local, SymbolEqualityComparer.Default)))]
                : [];
            ImmutableArray<(IExpressionStatementOperation Statement, IOperation View)> producers = [
                .. from effect in body.OfType<IExpressionStatementOperation>()
                   from view in effect.Operation is IInvocationOperation invocation ? NativeDestinations(invocation) : []
                   select (effect, view),
            ];
            bool Seeks(IOperation operation) => operation is ISimpleAssignmentOperation { Target: IPropertyReferenceOperation { Property: var property, Instance: { } source } }
                && !Sourced(property) && Overridden(property).Any(member => Same(member, position))
                && Variable(Stripped(source)) is { } owner && producers.Any(producer =>
                    producer.Statement.Operation is IInvocationOperation { Instance: { } receiver } call
                    && Among(call.TargetMethod, streamReads) && Same(Variable(Stripped(receiver)), owner));
            ImmutableArray<IOperation> writes = [.. body.Where(operation => operation switch {
                IInvocationOperation call => BufferCall(call, token),
                _ when Seeks(operation) => true,
                _ => Destination(operation) is { } target && Destinations(target).Any(destination => Storage(destination, fresh)),
            })];
            ImmutableHashSet<IOperation> uses = body.Any(static held => held is IBranchOperation { BranchKind: BranchKind.GoTo }) ||
                (producers.IsEmpty && (writes.IsEmpty || !body.OfType<IInvocationOperation>().Any(FillsView))) ? [] : BorrowedViews();
            bool Fits(IOperation operation) => operation switch {
                IInvocationOperation call => BufferCall(call, token) || uses.Contains(call) || TextWrite(call) || (readsView && Effect(call, token)),
                _ when Seeks(operation) => true,
                _ => Destination(operation) is { } target && Destinations(target).All(destination =>
                    destination is ILocalReferenceOperation { Local.IsRef: false } or IDiscardOperation || Storage(destination, fresh)),
            };
            bool stepped = body.OfType<IExpressionStatementOperation>().All(statement => Fits(statement.Operation));
            return (stepped && (writes.Length > 0 || !totals.IsEmpty || (loop is IWhileLoopOperation { Condition: { } condition } && ReadsView(condition)
                        && body.Select(Destination).OfType<ILocalReferenceOperation>().Any(local => Locals(condition).Contains(local.Local, SymbolEqualityComparer.Default)))
                    || (readsView && body.OfType<IExpressionStatementOperation>().Any(statement => Effect(statement.Operation, token)))
                    || body.OfType<IInvocationOperation>().Any(TextWrite)))
                ? (true, State(), uses)
                : (false, [], []);

            bool FillsView(IInvocationOperation call) => call.TargetMethod is { MethodKind: MethodKind.DelegateInvoke, ReturnsVoid: true }
                && call.Arguments.Any(argument => Among(argument.Parameter?.Type, writable));
            static bool Precedes(IExpressionStatementOperation first, IOperation next) =>
                Chain(first, static (IOperation held) => held.Parent switch {
                    ILoopOperation loop => loop,
                    IBlockOperation { Parent: ILoopOperation loop } => loop,
                    _ => null,
                }).Any(producer => EnclosingOperations(next).Any(consumer =>
                    consumer.Parent is IBlockOperation block && block == producer.Parent && consumer.Syntax.SpanStart > producer.Syntax.SpanStart));

            ImmutableHashSet<IOperation> BorrowedViews() {
                ILookup<ISymbol?, IOperation?> aliases = body.OfType<IVariableDeclaratorOperation>().ToLookup(static declaration => declaration.Symbol,
                    static declaration => declaration.Initializer?.Value, SymbolEqualityComparer.Default);
                ImmutableHashSet<ISymbol> rebindings = body.Where(static held => held is ILocalReferenceOperation or IParameterReferenceOperation && Written(held))
                    .Select(Variable).OfType<ISymbol>().ToImmutableHashSet(SymbolEqualityComparer.Default);
                bool Stable(ISymbol? root) => root is not null && !rebindings.Contains(root);
                (ISymbol? Region, IPropertySymbol? Projection) Region(IOperation value, bool writing) => Stripped(value) switch {
                    IPropertyReferenceOperation { Property: var property, Instance: { } owner }
                        when Among(property.ContainingType, spanOwners) && Variable(Stripped(owner)) is { } source => (source, property),
                    IConversionOperation conversion when Among(conversion.OperatorMethod, viewConversions) => Region(conversion.Operand, writing),
                    IInvocationOperation call when Among(call.TargetMethod, reshape) || (writing && Among(call.TargetMethod, columns)) =>
                        Receiver(call) is { } source ? Region(source, writing) : default,
                    ILocalReferenceOperation local when Stable(local.Local) && aliases[local.Local].FirstOrDefault() is { } initial && initial.Syntax.Span.End < local.Syntax.SpanStart
                        && Region(initial, writing) is { Region: not null } root => root,
                    var variable when Variable(variable) is { } source => (source, null),
                    _ => default,
                };
                ImmutableArray<(IExpressionStatementOperation Statement, ISymbol? Region, IPropertySymbol? Projection)> produced = [
                    .. from producer in producers
                       let buffer = Region(producer.View, writing: true)
                       where Stable(buffer.Region)
                       select (producer.Statement, buffer.Region, buffer.Projection),
                ];
                ImmutableArray<(IOperation Location, ISymbol? Region, IPropertySymbol? Projection)> consumed = [
                    .. from store in writes.OfType<IAssignmentOperation>()
                       from view in store.Value.DescendantsAndSelf().Select(IndexedView).OfType<IOperation>()
                       let buffer = Region(view, writing: false)
                       where Stable(buffer.Region)
                       select (view, buffer.Region, buffer.Projection),
                ];
                return [
                    .. from call in body.OfType<IInvocationOperation>()
                       where call.TargetMethod.ReturnsVoid && call.Arguments.Any(argument => Among(argument.Parameter?.Type, views)
                           && Region(argument.Value, writing: false) is var region
                           && (produced.Any(before => Same(before.Region, region.Region)
                                   && SymbolEqualityComparer.Default.Equals(before.Projection, region.Projection)
                                   && Precedes(before.Statement, call))
                               || (call.Parent is IExpressionStatementOperation statement && FillsView(call) && Among(argument.Parameter?.Type, writable)
                                   && consumed.Any(after => Same(after.Region, region.Region)
                                       && SymbolEqualityComparer.Default.Equals(after.Projection, region.Projection)
                                       && Precedes(statement, after.Location)))))
                       select call,
                ];
            }
            ImmutableHashSet<ISymbol> State() {
                ILookup<ISymbol?, IOperation> definitions = body.SelectMany(static operation => operation switch {
                    IVariableDeclaratorOperation { Initializer.Value: { } value } declared => [(Local: declared.Symbol, Value: value)],
                    IAssignmentOperation assignment => Destinations(assignment.Target).Select(Variable).OfType<ILocalSymbol>().Select(local => (Local: local, assignment.Value)),
                    _ => [],
                }).ToLookup(static row => row.Local, static row => row.Value, SymbolEqualityComparer.Default);
                return ControlFlow.Trace<ILocalSymbol, ISymbol>(writes.Concat(totals).SelectMany(Locals).Concat(loop switch {
                    IForLoopOperation { Condition: { } test } => Locals(test),
                    IWhileLoopOperation { Condition: { } test } => Locals(test),
                    _ => [],
                }), local => (definitions[local].SelectMany(Locals), [local]), depthFirst: false, token).ToImmutableHashSet(SymbolEqualityComparer.Default);
            }
        }
        static ISymbol? Assigned(IOperation? step) => step is IAssignmentOperation { Target: var target } ? Target(Stripped(target)) ?? Variable(Stripped(target)) : null;
        static IOperation? Single(IOperation? branch) =>
            branch switch {
                IBlockOperation block => Sole(block),
                IExpressionStatementOperation statement => Stripped(statement.Operation),
                _ => branch,
            };
        static bool Returned(IOperation? branch) => Single(branch) is IReturnOperation { ReturnedValue: not null };
        static ImmutableArray<IOperation> Steps(ISwitchCaseOperation section) => [.. section.Body.Where(static step => step is not IBranchOperation { BranchKind: BranchKind.Break })];
        static bool Chained(IConditionalOperation conditional) => conditional.Parent is IConditionalOperation outer && outer.WhenFalse == conditional;
        static IEnumerable<IOperation> EnclosingOperations(IOperation operation) =>
            Chain(operation.Parent, static held => held.Parent)
                .TakeWhile(static held => held is not (IAnonymousFunctionOperation or ILocalFunctionOperation));
        static bool CleanupState(IOperation operation, ILocalSymbol local) =>
            EnclosingOperations(operation).OfType<ITryOperation>().Any(attempt => attempt.Finally is { } cleanup && operation.Syntax.Span.End < cleanup.Syntax.SpanStart
                && cleanup.Descendants().OfType<ILocalReferenceOperation>().Any(read => Same(read.Local, local) && !Written(read) && Scoped(read, Extent(operation))));
        static bool CleanupGuard(IConditionalOperation conditional) => EnclosingOperations(conditional).OfType<ITryOperation>().Any(attempt =>
            attempt.Finally is { } cleanup && cleanup.Syntax.Span.Contains(conditional.Syntax.Span)
            && Locals(conditional.Condition).Any(local => attempt.Body.Descendants().Any(step => Scoped(step, Extent(conditional))
                && Destination(step) is { } target && Same(Variable(target), local))));
        static bool Terminates(IOperation branch) => branch switch {
            IReturnOperation { IsImplicit: false } or IThrowOperation or IBranchOperation { BranchKind: BranchKind.Continue or BranchKind.Break } => true,
            IBlockOperation { Operations: [.., var tail] } => Terminates(tail),
            { Syntax: FixedStatementSyntax fixedStatement } when branch.ChildOperations.LastOrDefault() is { } body && body.Syntax == fixedStatement.Statement =>
                Terminates(body),
            _ => false,
        };
        bool Acts(IOperation branch, CancellationToken token) => branch switch {
            IBlockOperation body => body.Operations.Length > 0 && body.Operations.All(step => Acts(step, token)),
            IExpressionStatementOperation statement => Effect(Stripped(statement.Operation), token)
                || Loops(statement).Any(loop => Within(loop, token).Uses.Contains(statement.Operation)),
            IConditionalOperation { WhenTrue: var yes, WhenFalse: var no } => Acts(yes, token) && (no is null || Acts(no, token)),
            IReturnOperation { IsImplicit: false } or IThrowOperation or IBranchOperation { BranchKind: BranchKind.Continue or BranchKind.Break } => true,
            _ => false,
        };
        bool Shaped(IOperation statement, CancellationToken token) =>
            statement switch {
                IConditionalOperation { WhenTrue: var yes, WhenFalse: { } no } =>
                    (Assigned(Single(yes)) is { } target && Same(Assigned(Single(no)), target)) || (Returned(yes) && Returned(no))
                    || (Acts(yes, token) && Acts(no, token)),
                IConditionalOperation { WhenTrue: var yes, WhenFalse: null } conditional => Terminates(yes) || Acts(yes, token)
                    || (Single(yes) is IInvocationOperation { TargetMethod.ReturnsVoid: true } && CleanupGuard(conditional)),
                ISwitchOperation { Cases: var cases } =>
                    cases.Select(Steps).ToImmutableArray() is var bodies
                    && bodies.All(static body => body is [var only] && (Returned(only) || Assigned(Single(only)) is not null))
                    && !bodies.Select(static body => Assigned(Single(body[0]))).Distinct(SymbolEqualityComparer.Default).Skip(1).Any(),
                _ => false,
            };
        static ILocalSymbol? Reassigned(IOperation operation) =>
            Destination(operation)
                is ILocalReferenceOperation { IsDeclaration: false, Local: { IsRef: false, IsConst: false } local } ? local : null;
        static bool LateBinding(IOperation operation, ILocalSymbol local, CancellationToken token) =>
            operation is ISimpleAssignmentOperation && !Loops(operation).Any() && Extent(operation) is { } extent
            && local.DeclaringSyntaxReferences is [var declaration] && extent.Syntax.Span.Contains(declaration.Span)
            && declaration.GetSyntax(token) is VariableDeclaratorSyntax { Initializer: null }
            && !extent.Descendants().Any(held => held is IBranchOperation { BranchKind: BranchKind.GoTo }
                || (held is ILocalReferenceOperation read && read.Parent != operation && Same(read.Local, local) && Written(read)));
        (bool Required, ImmutableHashSet<ISymbol> State, ImmutableHashSet<IOperation> Uses) Within(ILoopOperation loop, CancellationToken token) =>
            kernels.GetOrAdd(loop, held => Kernel(held, token));
        static IEnumerable<ILoopOperation> Loops(IOperation operation) => EnclosingOperations(operation).OfType<ILoopOperation>();
        bool KernelState(IOperation operation, ILocalSymbol local, CancellationToken token) =>
            Loops(operation).Any(loop => Within(loop, token) is { Required: true, State: var state } && (state.Contains(local) || ReadsView(operation)));
        return [new Rule.Operations<IOperation>([OperationKind.Loop, OperationKind.Conditional, OperationKind.Switch, OperationKind.SimpleAssignment, OperationKind.CompoundAssignment,
            OperationKind.Increment, OperationKind.Decrement, OperationKind.CoalesceAssignment], (operation, analysis) =>
            (operation switch {
                ILoopOperation loop when !Within(loop, analysis.CancellationToken).Required => (Head: loop.Syntax.GetFirstToken().ValueText, Kind: "loop", Form: "a query or `Fold`"),
                IConditionalOperation { Type: null } conditional when !Chained(conditional) && !Shaped(conditional, analysis.CancellationToken) =>
                    (Head: conditional.Syntax.GetFirstToken().ValueText, Kind: "statement conditional", Form: "a `switch` or `?:` expression"),
                ISwitchOperation switched when !Shaped(switched, analysis.CancellationToken) => (Head: switched.Syntax.GetFirstToken().ValueText, Kind: "switch statement", Form: "a `switch` expression"),
                _ when Reassigned(operation) is { } local
                    && !Loops(operation).Any(loop => loop.Locals.Contains(local, SymbolEqualityComparer.Default))
                    && !LateBinding(operation, local, analysis.CancellationToken)
                    && !EnclosingOperations(operation).Any(held => held is IConditionalOperation or ISwitchOperation && Shaped(held, analysis.CancellationToken))
                    && !CleanupState(operation, local)
                    && !KernelState(operation, local, analysis.CancellationToken) =>
                    (Head: local.Name, Kind: "reassigned local", Form: "one binding per value, or `with` for a changed copy"),
                _ => default,
            }) is { Head: { } head, Kind: var kind, Form: var form } && !Hosted(analysis.ContainingSymbol)
                ? [Diagnostic.Create(Descriptors.Statement, operation.Syntax.GetFirstToken().GetLocation(), head, kind, form)]
                : [])];
    }
}
