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
        ImmutableArray<IMethodSymbol> transfers = [
            .. views.SelectMany(static view => Members(view, nameof(Span<>.CopyTo), nameof(Span<>.TryCopyTo))),
            .. types.Present("System.Buffers.Binary.BinaryPrimitives", "System.Numerics.Tensors.TensorPrimitives", "SixLabors.ImageSharp.PixelFormats.PixelOperations`1")
                .Where(static owner => !Sourced(owner)).SelectMany(static owner => owner.GetMembers().OfType<IMethodSymbol>()).Where(method => method.Parameters.Any(parameter => Among(parameter.Type, writable))),
        ];
        ImmutableArray<IMethodSymbol> inPlace = [.. writable.SelectMany(static view => Members(view, nameof(Span<>.Fill), nameof(Span<>.Clear)))];
        ImmutableArray<IMethodSymbol> textWriters = [.. Members(types.Resolved(typeof(StringBuilder)), nameof(StringBuilder.Append))
            .Where(static method => method.Parameters.Any(static parameter => parameter is { RefKind: RefKind.Ref, Type.IsRefLikeType: true }))];
        ImmutableArray<IMethodSymbol> statements = [
            .. Members(types.GetOrCreateTypeByMetadataName("SkiaSharp.SKCanvas"), "SaveLayer"),
            .. Members(types.GetOrCreateTypeByMetadataName("SkiaSharp.SKPathBuilder"), "Close"),
        ];
        ImmutableArray<IMethodSymbol> asSpan = Members(types.Resolved(typeof(MemoryExtensions)), nameof(MemoryExtensions.AsSpan));
        ImmutableArray<IMethodSymbol> asMemory = [.. types.Present("System.Memory`1", "System.ReadOnlyMemory`1")
            .Where(static type => !Sourced(type)).SelectMany(static type => Members(type, WellKnownMemberNames.ImplicitConversionName))];
        ConcurrentDictionary<ILoopOperation, (bool Required, ImmutableHashSet<ISymbol> State)> kernels = [];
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
        bool BufferCall(IInvocationOperation call) =>
            (call.Instance is not null && Among(call.TargetMethod, inPlace))
            || (Among(call.TargetMethod, transfers) && call.Arguments.Any(argument => Among(argument.Parameter?.Type, writable)));
        ImmutableHashSet<ISymbol> FreshArrays(IOperation extent) {
            ILookup<ISymbol, ILocalReferenceOperation> reads = extent.Descendants().OfType<ILocalReferenceOperation>().ToLookup(static read => read.Local, SymbolEqualityComparer.Default);
            return extent.Descendants().OfType<IVariableDeclaratorOperation>()
                .Where(declared => Extent(declared) == extent && declared.Initializer?.Value is { } value
                    && (Stripped(value) switch {
                        IArrayCreationOperation { Type: IArrayTypeSymbol { Rank: 1 } } => true,
                        IInvocationOperation call => Among(call.TargetMethod, allocate),
                        _ => false,
                    })
                    && reads[declared.Symbol].All(read => Extent(read) == extent && (Consumer(read) switch {
                        IArrayElementReferenceOperation element => Chain<IOperation>(element,
                            static held => held.Parent is IFieldReferenceOperation { Field.ContainingType.IsValueType: true } field && field.Instance == held ? field : null)
                            .Last() is { } slot && slot.Syntax.Parent is not RefExpressionSyntax
                            && Consumer(slot) is not (IAddressOfOperation or IArgumentOperation { Parameter.RefKind: not RefKind.None }),
                        IPropertyReferenceOperation { Property: { Name: nameof(Array.Length), ContainingType.SpecialType: SpecialType.System_Array } } => true,
                        IArgumentOperation { Parent: IInvocationOperation view } when Among(view.TargetMethod, asSpan) =>
                            Consumer(view) is IInvocationOperation writer && writer.Instance == view && BufferCall(writer),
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
        bool Storage(IOperation target, ImmutableHashSet<ISymbol> fresh) => Stripped(target) switch {
            IArrayElementReferenceOperation element => Variable(Stripped(element.ArrayReference)) is { } array && fresh.Contains(array),
            IPropertyReferenceOperation { Property.RefKind: RefKind.Ref, Instance.Type: var owner } => Among(owner, writable),
            IImplicitIndexerReferenceOperation { IndexerSymbol: IPropertySymbol { RefKind: RefKind.Ref }, Instance.Type: var owner } => Among(owner, writable),
            IFieldReferenceOperation { Field.ContainingType.IsValueType: true, Instance: { } parent } => Storage(parent, fresh),
            ILocalReferenceOperation { Local: { RefKind: RefKind.Ref } local } => Ancestor<IForEachLoopOperation>(target, loop =>
                Among(Stripped(loop.Collection).Type, writable) && loop.Locals.Contains(local, SymbolEqualityComparer.Default)) is not null,
            _ => false,
        };
        static IEnumerable<ILocalSymbol> Locals(IOperation operation) => operation.DescendantsAndSelf().OfType<ILocalReferenceOperation>().Select(static read => read.Local);
        bool ViewAccess(IOperation held) => held switch {
            IPropertyReferenceOperation { Property.IsIndexer: true, Instance.Type: var owner } => Among(owner, views),
            IImplicitIndexerReferenceOperation { Instance.Type: var owner } => Among(owner, views),
            _ => false,
        };
        bool ReadsView(IOperation operation) => operation.DescendantsAndSelf().Any(ViewAccess);
        (bool Required, ImmutableHashSet<ISymbol> State) Kernel(ILoopOperation loop, CancellationToken token) {
            IOperation extent = Extent(loop);
            ImmutableArray<IOperation> body = [.. loop.Body.DescendantsAndSelf()
                .Where(held => held is not (IAnonymousFunctionOperation or ILocalFunctionOperation) && Extent(held) == extent)];
            ImmutableHashSet<ISymbol> fresh = body.Any(static held => held is IArrayElementReferenceOperation) ? arrays.GetValue(extent, FreshArrays) : [];
            bool WritesBuffer(IOperation operation) =>
                operation is IInvocationOperation call ? BufferCall(call) : Destination(operation) is { } target && Destinations(target).Any(destination => Storage(destination, fresh));
            bool Fits(IOperation operation) => operation switch {
                IInvocationOperation call => BufferCall(call) || (Among(call.TargetMethod, textWriters) && ReadsView(call)),
                _ => Destination(operation) is { } target && Destinations(target).All(destination =>
                    destination is ILocalReferenceOperation { Local.IsRef: false } or IDiscardOperation || Storage(destination, fresh)),
            };
            ImmutableArray<IOperation> writes = [.. body.Where(WritesBuffer)];
            bool stepped = body.OfType<IExpressionStatementOperation>().All(statement => Fits(statement.Operation));
            return (stepped && (writes.Length > 0 || (loop is IWhileLoopOperation { Condition: { } condition } && ReadsView(condition)
                        && body.Select(Destination).OfType<ILocalReferenceOperation>().Any(local => Locals(condition).Contains(local.Local, SymbolEqualityComparer.Default)))
                    || body.OfType<IInvocationOperation>().Any(call => Among(call.TargetMethod, textWriters) && ReadsView(call))))
                ? (true, State())
                : (false, ImmutableHashSet<ISymbol>.Empty);

            ImmutableHashSet<ISymbol> State() {
                ILookup<ISymbol, IOperation> definitions = body.SelectMany(static operation => operation switch {
                    IVariableDeclaratorOperation { Initializer.Value: { } value } declared => [(Local: declared.Symbol, Value: value)],
                    IAssignmentOperation assignment => Destinations(assignment.Target).Select(Variable).OfType<ILocalSymbol>().Select(local => (Local: local, Value: assignment.Value)),
                    _ => [],
                }).ToLookup(static row => row.Local, static row => row.Value, SymbolEqualityComparer.Default);
                return ControlFlow.Trace<ILocalSymbol, ISymbol>(writes.SelectMany(Locals).Concat(loop switch {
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
        bool DirectEffect(IOperation? branch) => Single(branch) is IInvocationOperation call
            && ((call.TargetMethod is { MethodKind: MethodKind.Ordinary, ReturnsVoid: true } method && !Sourced(method)) || Among(call.TargetMethod, statements) || BufferCall(call));
        bool OnlyBufferWrites(IOperation branch) => branch switch {
            IConditionalOperation { WhenTrue: var yes, WhenFalse: var no } => OnlyBufferWrites(yes) && (no is null || OnlyBufferWrites(no)),
            _ => Single(branch) is IInvocationOperation call && BufferCall(call),
        };
        bool Shaped(IOperation statement) =>
            statement switch {
                IConditionalOperation { WhenTrue: var yes, WhenFalse: { } no } =>
                    (Assigned(Single(yes)) is { } target && Same(Assigned(Single(no)), target)) || (Returned(yes) && Returned(no))
                    || (OnlyBufferWrites(yes) && OnlyBufferWrites(no)),
                IConditionalOperation { WhenTrue: var yes, WhenFalse: null, Parent: IBlockOperation { Operations: var steps } } conditional =>
                    DirectEffect(yes) || (Returned(yes) && steps.ElementAtOrDefault(steps.IndexOf(conditional) + 1) is IReturnOperation { ReturnedValue: not null }),
                IConditionalOperation { WhenTrue: var yes, WhenFalse: null } => DirectEffect(yes),
                ISwitchOperation { Cases: var cases } =>
                    cases.Select(Steps).ToImmutableArray() is var bodies
                    && bodies.All(static body => body is [var only] && (Returned(only) || Assigned(Single(only)) is not null))
                    && !bodies.Select(static body => Assigned(Single(body[0]))).Distinct(SymbolEqualityComparer.Default).Skip(1).Any(),
                _ => false,
            };
        static ILocalSymbol? Reassigned(IOperation operation) =>
            Destination(operation)
                is ILocalReferenceOperation { IsDeclaration: false, Local: { IsRef: false, IsConst: false } local } ? local : null;
        (bool Required, ImmutableHashSet<ISymbol> State) Within(ILoopOperation loop, CancellationToken token) =>
            kernels.GetOrAdd(loop, held => Kernel(held, token));
        bool KernelState(IOperation operation, ILocalSymbol local, CancellationToken token) =>
            Chain(operation.Parent, static held => held.Parent).TakeWhile(static held => held is not (IAnonymousFunctionOperation or ILocalFunctionOperation))
                .OfType<ILoopOperation>().Any(loop => Within(loop, token) is { Required: true, State: var state } && (state.Contains(local) || ReadsView(operation)));
        return [new Rule.Operations<IOperation>([OperationKind.Loop, OperationKind.Conditional, OperationKind.Switch, OperationKind.SimpleAssignment, OperationKind.CompoundAssignment,
            OperationKind.Increment, OperationKind.Decrement, OperationKind.CoalesceAssignment], (operation, analysis) =>
            (operation switch {
                ILoopOperation loop when !Within(loop, analysis.CancellationToken).Required => (Head: loop.Syntax.GetFirstToken().ValueText, Kind: "loop", Form: "a query or `Fold`"),
                IConditionalOperation { Type: null } conditional when !Chained(conditional) && !Shaped(conditional) =>
                    (Head: conditional.Syntax.GetFirstToken().ValueText, Kind: "statement conditional", Form: "a `switch` or `?:` expression"),
                ISwitchOperation switched when !Shaped(switched) => (Head: switched.Syntax.GetFirstToken().ValueText, Kind: "switch statement", Form: "a `switch` expression"),
                _ when Reassigned(operation) is { } local
                    && Ancestor<ILoopOperation>(operation, loop => loop.Locals.Contains(local, SymbolEqualityComparer.Default)) is null
                    && Ancestor<IOperation>(operation, held => held is IConditionalOperation or ISwitchOperation && Shaped(held)) is null
                    && !KernelState(operation, local, analysis.CancellationToken) =>
                    (Head: local.Name, Kind: "reassigned local", Form: "one binding per value, or `with` for a changed copy"),
                _ => default,
            }) is { Head: { } head, Kind: var kind, Form: var form } && !Hosted(analysis.ContainingSymbol)
                ? [Diagnostic.Create(Descriptors.Statement, operation.Syntax.GetFirstToken().GetLocation(), head, kind, form)]
                : [])];
    }
}
