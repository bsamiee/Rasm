using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;
using Taraz.CSharp.Resources;
using Taraz.CSharp.Semantics;

namespace Taraz.CSharp.State;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class RetriedEffectRule() : CompilationStartAnalyzer(Descriptors.RetriedEffect) {
    private closed record RetryFact {
        internal sealed record Call(CallGraph.Edge Edge) : RetryFact;
        internal sealed record Stored(CallGraph.Edge Edge, Location Construction, IPropertySymbol Property) : RetryFact;
        internal sealed record Receiver(Location Construction, ISymbol Target, ISymbol Caller, Location Site) : RetryFact;
        internal sealed record Use(ISymbol Input, ISymbol Target) : RetryFact;
        internal sealed record Creation(Diagnostic Finding) : RetryFact;
        internal sealed record Callback(Location Site, string Method, ImmutableArray<IMethodSymbol> Targets) : RetryFact;

        internal sealed record Effect(ISymbol Caller, Location Site, ImmutableArray<ISymbol> Variables, bool IsLocalByAny) : RetryFact {
            internal bool Leaves(ISymbol body, ISymbol root)
                => !(IsLocalByAny ? Variables.Any(variable => IsLocalTo(variable, body, root)) : Variables.All(variable => IsLocalTo(variable, body, root)));

            private static bool IsLocalTo(ISymbol variable, ISymbol body, ISymbol root)
                => variable is ILocalSymbol { RefKind: RefKind.None } or IParameterSymbol
                && variable.ContainingSymbol is { } owner
                && (IsSame(owner, body) || IsSame(owner, root)
                    || (owner is IMethodSymbol && ContainingSymbols(body).Any(scope => IsSame(scope, owner))
                        && !ContainingSymbols(root).Skip(1).Any(scope => IsSame(scope, owner))));
        }
    }

    private sealed class Retries(CompilationStart host) : ScopeAnalyzer<RetryFact, CompilationAnalysisContext> {
        private static readonly ImmutableArray<OperationKind> s_kinds = [
            .. CallGraph.s_kinds, OperationKind.ExpressionStatement, OperationKind.SimpleAssignment, OperationKind.CoalesceAssignment, OperationKind.DeconstructionAssignment,
            OperationKind.VariableDeclarator,
        ];

        private readonly EffectCalls _effects = host.Table(static start => new EffectCalls(start));
        private readonly ConcurrentDictionary<INamedTypeSymbol, bool> _hasCallbacks = new(SymbolEqualityComparer.Default);
        private readonly ImmutableArray<ISymbol> _nativeLoads = host.Members("O:System.Runtime.InteropServices.NativeLibrary.Load");
        private readonly Disposal _disposal = host.Table(static start => new Disposal(start));
        private readonly Ownership _ownership = host.Table(static start => new Ownership(start));
        private readonly INamedTypeSymbol? _exception = host.Type(typeof(Exception));
        private readonly INamedTypeSymbol? _doesNotReturn = host.Type("T:System.Diagnostics.CodeAnalysis.DoesNotReturnAttribute");
        private readonly INamedTypeSymbol? _doesNotReturnIf = host.Type("T:System.Diagnostics.CodeAnalysis.DoesNotReturnIfAttribute");
        private readonly Mutations _mutations = Mutations.For(host);
        private readonly LanguageExtSymbols _package = LanguageExtSymbols.For(host);

        private readonly ImmutableArray<ISymbol> _checks = host.Members(
            $"O:{typeof(GC).FullName}.{nameof(GC.KeepAlive)}", "O:System.Threading.CancellationToken.ThrowIfCancellationRequested");

        private readonly ImmutableArray<ISymbol> _lazyReads = host.Members(
            $"P:{typeof(Lazy<>).FullName}.{nameof(Lazy<>.Value)}", "O:Microsoft.VisualStudio.Threading.AsyncLazy`1.GetValue", "O:Microsoft.VisualStudio.Threading.AsyncLazy`1.GetValueAsync");

        private readonly ImmutableArray<ISymbol> _weakCaches = host.Members("O:System.Runtime.CompilerServices.ConditionalWeakTable`2.GetOrCreateValue");

        internal override ImmutableArray<OperationKind> Kinds => s_kinds;

        protected override IEnumerable<RetryFact> Facts(IOperation operation, OperationAnalysisContext analysis)
            => IsQuoted(operation, host) || IsInside<INameOfOperation>(operation) ? [] : Calls(operation, analysis).Concat(RecordUses(operation, analysis))
                .Concat(_mutations.RetriedArguments(operation).Select(argument => Retry(argument, analysis))
                    .Append(TransactionRetry(operation, analysis)).Append(EffectOf(operation, analysis)).OfType<RetryFact>());

        private IEnumerable<RetryFact> Calls(IOperation operation, OperationAnalysisContext analysis)
            => CallGraph.Instance(operation) is { } receiver && IsOneOf(TargetSymbol(operation), _lazyReads)
                ? from creation in host.Flow(analysis, operation).LocalOrigins(receiver).OfType<IObjectCreationOperation>()
                  from edge in CallGraph.Edges(host, creation, analysis)
                  where edge.Taker is IMethodSymbol constructor && _mutations.IsLazyConstructor(constructor) && Mutations.TakesDelegate(constructor)
                  select new RetryFact.Call(edge with { Caller = CallGraph.Caller(operation, analysis), Taker = null })
                : _effects.Edges(operation, analysis).Where(edge => !_mutations.IsStoredArgument(edge.CallbackParameter))
                    .Select(RetryFact (edge) => StoredProperty(edge.CallbackParameter) is { } property
                        ? new RetryFact.Stored(edge, operation.Syntax.GetLocation(), property) : new RetryFact.Call(edge));

        private static IPropertySymbol? StoredProperty(IParameterSymbol? argument)
            => argument?.OriginalDefinition is { ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.Constructor, ContainingType: { IsRecord: true } record } } parameter
                ? (IsInSource(parameter) ? DeclaredOperations.StoredMembers(parameter, []) : record.GetMembers(parameter.Name))
                    .OfType<IPropertySymbol>().FirstOrDefault(property => property is { IsStatic: false, SetMethod.IsInitOnly: true }
                        && SymbolEqualityComparer.Default.Equals(property.Type, parameter.Type))
                : null;

        private ImmutableArray<IOperation> Origins(IOperation value, OperationAnalysisContext analysis)
            => SkipConversions(value) switch {
                (IObjectCreationOperation or IPropertyReferenceOperation or IInstanceReferenceOperation) and var direct => [direct],
                _ => host.Flow(analysis, value).ReachingDefinitions(value),
            };

        private static IMethodSymbol? CalledMethod(IOperation operation)
            => TargetSymbol(operation) switch {
                IMethodSymbol method => method,
                IPropertySymbol property when !IsWriteOnly(operation) => property.GetMethod,
                _ => null,
            };

        private IObjectCreationOperation? RecordCreation(IOperation origin, CancellationToken token)
            => origin switch {
                IObjectCreationOperation created => created,
                _ when CalledMethod(origin) is { } method && IsFollowed(method) && host.ReturnedValue(method, token) is IObjectCreationOperation returned => returned,
                _ => null,
            };

        private bool HasSourceCallback(IOperation invoked, OperationAnalysisContext analysis) {
            bool Follows(IOperation value)
                => CallGraph.DelegateMethod(value) is { } direct ? IsFollowed(direct)
                    : Root(value) == Root(invoked) && Origins(value, analysis) is { IsEmpty: false } targets
                        && targets.All(target => CallGraph.DelegateMethod(target) is { } method && IsFollowed(method));

            return Origins(invoked, analysis) is { IsEmpty: false } delegates && delegates.All(origin => origin is IPropertyReferenceOperation {
                Property: { ContainingType.IsRecord: true } property, Instance: { } receiver,
            } && Origins(receiver, analysis) is { IsEmpty: false } values && values.All(value => RecordCreation(value, analysis.CancellationToken) is { } creation
                && creation.Arguments.Any(argument => IsSame(StoredProperty(argument.Parameter), property) && Follows(argument.Value))));
        }

        private IEnumerable<RetryFact> RecordUses(IOperation operation, OperationAnalysisContext analysis) {
            IEnumerable<RetryFact> Use(IOperation receiver, ISymbol target)
                => Origins(receiver, analysis).Select(RetryFact? (origin) => origin switch {
                    IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } => new RetryFact.Use(CallGraph.Caller(operation, analysis), target),
                    IParameterReferenceOperation { Parameter: var input } when IsSame(input.ContainingSymbol, CallGraph.Caller(operation, analysis)) => new RetryFact.Use(input, target),
                    _ when RecordCreation(origin, analysis.CancellationToken) is { } creation
                        => new RetryFact.Receiver(creation.Syntax.GetLocation(), target, CallGraph.Caller(operation, analysis), operation.Syntax.GetLocation()),
                    _ => null,
                }).OfType<RetryFact>();

            bool HoldsCallback(ITypeSymbol? type)
                => type is INamedTypeSymbol { IsRecord: true } record && _hasCallbacks.GetOrAdd(record, static owner => owner.InstanceConstructors.Any(Mutations.TakesDelegate));

            return operation switch {
                IInvocationOperation { TargetMethod.MethodKind: MethodKind.DelegateInvoke, Instance: { } invoked }
                    => Origins(invoked, analysis).SelectMany(origin => origin switch {
                        IPropertyReferenceOperation { Property: { ContainingType.IsRecord: true } property, Instance: { } instance } => Use(instance, property),
                        IParameterReferenceOperation input when StoredProperty(input.Parameter) is { } property => [new RetryFact.Use(CallGraph.Caller(operation, analysis), property)],
                        _ => [],
                    }),
                _ when CalledMethod(operation) is { } method && IsInSource(method)
                    => (CallGraph.Instance(operation) is { } instance && HoldsCallback(instance.Type) ? Use(instance, method) : [])
                        .Concat(CallGraph.Arguments(operation).SelectMany(argument => argument.Parameter is { } input && HoldsCallback(input.Type) ? Use(argument.Value, input) : [])),
                _ => [],
            };
        }

        protected override IEnumerable<Diagnostic> Find(ImmutableArray<RetryFact> facts, CompilationAnalysisContext end) {
            ILookup<ISymbol, ISymbol> uses = facts.OfType<RetryFact.Use>().ToLookup(static use => use.Target, static use => use.Input, DeclarationComparer.s_shared);
            ILookup<Location, RetryFact.Receiver> receivers = facts.OfType<RetryFact.Receiver>().ToLookup(static receiver => receiver.Construction);
            IEnumerable<CallGraph.Edge> invoked =
                from slots in facts.OfType<RetryFact.Stored>().GroupBy(static slot => slot.Property, DeclarationComparer.s_shared)
                let inputs = TraverseBreadthFirst([slots.Key], target => uses[target], DeclarationComparer.s_shared).ToImmutableHashSet(DeclarationComparer.s_shared)
                from slot in slots
                from edge in receivers[slot.Construction].Where(receiver => inputs.Contains(receiver.Target))
                    .Select(receiver => slot.Edge with { Caller = receiver.Caller, Site = receiver.Site })
                    .Concat(inputs.Contains(slot.Property.ContainingType) ? [slot.Edge] : [])
                select edge;
            Repetitions repetitions = new(
                new CallGraph(host, facts.OfType<RetryFact.Call>().Select(static fact => fact.Edge).Concat(invoked)),
                facts.OfType<RetryFact.Effect>().ToLookup(static effect => effect.Caller, SymbolEqualityComparer.Default), _mutations, end.CancellationToken);
            return facts.OfType<RetryFact.Creation>().Select(static creation => creation.Finding).Concat(
                from callback in facts.OfType<RetryFact.Callback>()
                from site in callback.Targets.Select(CallGraph.Node).Select(repetitions.Site).OfType<Location>().Take(1)
                select Diagnostic.Create(
                    Descriptors.RetriedEffect, callback.Site, callback.Method, site.SourceTree!.GetText(end.CancellationToken).ToString(site.SourceSpan)));
        }

        private RetryFact? Retry(IArgumentOperation argument, OperationAnalysisContext analysis)
            => argument switch {
                { Parent: IInvocationOperation call } when _package.IsEffect(call.Type) && IsResultDiscarded(call) => null,
                { Parameter.OriginalDefinition.Type.TypeKind: TypeKind.Delegate, Parent: { } call } when TargetSymbol(call) is { } target
                    => new RetryFact.Callback(argument.Syntax.GetLocation(), DisplayName(target), [
                        .. CallGraph.Targets(host, argument.Value, analysis),
                        .. InvokedState(argument, call, analysis),
                    ]),
                { Parent: IInvocationOperation { TargetMethod: var method } }
                    when (method.ReturnType.SpecialType is SpecialType.System_Boolean || SymbolEqualityComparer.Default.Equals(method.ReturnType, argument.Parameter?.Type)
                            || Mutations.TakesDelegate(method))
                        && argument.Value.DescendantsAndSelf(InSameFunction).FirstOrDefault(value => IsCreation(value, analysis.CancellationToken)) is { } creation
                    => new RetryFact.Creation(Diagnostic.Create(Descriptors.RetriedEffect, argument.Syntax.GetLocation(), DisplayName(method), creation.Syntax)),
                _ => null,
            };

        private IEnumerable<IMethodSymbol> InvokedState(IArgumentOperation factory, IOperation call, OperationAnalysisContext analysis)
            => call is IInvocationOperation invocation && factory.Parameter?.OriginalDefinition.Type is INamedTypeSymbol {
                DelegateInvokeMethod.Parameters: [.., { Type: ITypeParameterSymbol { TypeParameterKind: TypeParameterKind.Method } input }],
            } && Lambda(factory.Value) is { } callback && callback.Symbol.Parameters is [.., { Type.TypeKind: TypeKind.Delegate } state]
                && callback.Body.Descendants(InSameFunction).OfType<IInvocationOperation>().Any(use => use.TargetMethod.MethodKind is MethodKind.DelegateInvoke
                    && use.Instance is { } value && Origins(value, analysis).Any(origin => IsSame(Variable(origin), state)))
                ? invocation.Arguments.Where(argument => _mutations.IsStoredArgument(argument.Parameter) && IsSame(argument.Parameter?.OriginalDefinition.Type, input))
                    .SelectMany(argument => CallGraph.Targets(host, argument.Value, analysis))
                : [];

        private RetryFact.Creation? TransactionRetry(IOperation operation, OperationAnalysisContext analysis)
            => operation is IInvocationOperation { Arguments: [var argument] } transaction && _package.IsTransactionCallback(argument)
                && _package.EvaluatesHere(transaction) && Lambda(argument.Value) is { Symbol: { IsAsync: false } callback, Body: var body }
                && body.Descendants(InSameFunction).ToImmutableArray() is var steps
                && steps.Where(_mutations.IsTransactionalWrite).ToImmutableArray() is { IsEmpty: false } writes
                && host.Flow(analysis, body) is var flow
                && steps.FirstOrDefault(step => !_mutations.IsTransactionalWrite(step) && EffectOf(step, analysis) is { } effect && effect.Leaves(callback, callback)
                    && writes.Any(write => (flow.Reaches(step, write, static _ => false) && flow.ExitsNormally(write))
                        || (flow.Reaches(write, step, static _ => false) && flow.ExitsNormally(step)))) is { } misplaced
                ? new RetryFact.Creation(Diagnostic.Create(Descriptors.RetriedEffect, argument.Syntax.GetLocation(), DisplayName(transaction.TargetMethod), misplaced.Syntax))
                : null;

        private RetryFact.Effect? EffectOf(IOperation operation, OperationAnalysisContext analysis)
            => operation switch {
                _ when (operation is IExpressionStatementOperation statement ? statement.Operation : operation) is var step
                    && (step is ICoalesceAssignmentOperation
                        || (step is ISimpleAssignmentOperation assignment && FillsCache(assignment, analysis.ContainingSymbol))
                        || (step is IInvocationOperation { TargetMethod: var insertion } && (_mutations.IsInsertion(insertion) || IsOneOf(insertion, _weakCaches)))) => null,
                _ when IsCreation(operation, analysis.CancellationToken) && ExplicitParent(operation) is not (IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol.IsUsing: true } }
                    or IUsingOperation) => SharedEffect(operation, analysis),
                IInvocationOperation { TargetMethod: { ReturnsByRef: false, ReturnsByRefReadonly: false } } call
                    when call.Arguments.Where(static argument => argument.Parameter?.RefKind is RefKind.Ref or RefKind.Out).ToImmutableArray() is { IsEmpty: false } outputs
                    => AssignmentEffect(operation, outputs.Select(static argument => argument.Value), analysis),
                IExpressionStatementOperation { Operation: IInvocationOperation { TargetMethod: var method } }
                    when IsOneOf(method, _checks) || FindAttribute(method, _doesNotReturn) is not null
                        || method.Parameters.Any(parameter => FindAttribute(parameter, _doesNotReturnIf) is not null) || InheritsFrom(method.ContainingType, _exception)
                        || (!method.IsExtensionMethod && !method.IsStatic && IsFollowed(method))
                    => null,
                IExpressionStatementOperation { Operation: IInvocationOperation { TargetMethod.MethodKind: MethodKind.DelegateInvoke, Instance: { } invoked } }
                    when HasSourceCallback(invoked, analysis) => null,
                IExpressionStatementOperation { Operation: IInvocationOperation { TargetMethod: var mutator } call }
                    when _mutations.IsMutator(mutator) && IsCreatedPerInstance(mutator.IsExtensionMethod ? Receiver(call) : call.Instance, analysis) => null,
                IExpressionStatementOperation { Operation: IInvocationOperation call } when (call.TargetMethod.IsExtensionMethod ? Receiver(call) : call.Instance) is { } receiver
                    => LocalVariables(receiver, analysis) is { IsEmpty: false } variables
                        ? new(CallGraph.Caller(operation, analysis), operation.Syntax.GetLocation(), variables, IsLocalByAny: false)
                        : SharedEffect(operation, analysis),
                IExpressionStatementOperation { Operation: IInvocationOperation { TargetMethod: { IsStatic: true } method } } when IsFollowed(method) => null,
                IExpressionStatementOperation { Operation: IInvocationOperation call } => new(
                    CallGraph.Caller(operation, analysis), operation.Syntax.GetLocation(), [
                        .. call.Arguments.Where(static argument => argument.Parameter is { RefKind: RefKind.Ref or RefKind.Out } or { Type.TypeKind: TypeKind.Array })
                            .SelectMany(argument => LocalVariables(argument.Value, analysis).Take(1)),
                    ], IsLocalByAny: true),
                IExpressionStatementOperation { Operation: IAssignmentOperation { Target: var target } } => AssignmentEffect(operation, [target], analysis),
                IIncrementOrDecrementOperation { Target: var target } => AssignmentEffect(operation, [target], analysis),
                IAssignmentOperation {
                    Parent: not (IExpressionStatementOperation or IObjectOrCollectionInitializerOperation or IAnonymousObjectCreationOperation), Target: var target,
                } => AssignmentEffect(operation, [target], analysis),
                IVariableDeclaratorOperation { Initializer.Value: var value, Symbol: var variable }
                    when SkipConversions(value) is IInvocationOperation or IAwaitOperation && (variable.Name is "_" || IsSame(variable.Type, _package.Unit)) => SharedEffect(operation, analysis),
                _ => null,
            };

        private static bool FillsCache(ISimpleAssignmentOperation assignment, ISymbol owner)
            => assignment.Target is IFieldReferenceOperation { Field: { AssociatedSymbol: IPropertySymbol { SetMethod: null } property } field, Instance: var receiver }
            && IsSame(property, AssociatedMember(owner))
            && ExplicitParent(assignment) is IConditionalOperation { Condition: var condition, WhenFalse: { } other, WhenTrue: var first }
            && (SkipConversions(condition) is IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, Operand: var operand }
                ? SkipConversions(operand) : SkipConversions(condition)) is IPropertyReferenceOperation { Instance: IFieldReferenceOperation tested }
            && IsSame(tested.Field, field) && IsSameValue(tested.Instance, receiver)
            && SkipConversions(SkipConversions(first) == assignment ? other : first) is IFieldReferenceOperation retained
            && IsSame(retained.Field, field) && IsSameValue(retained.Instance, receiver)
            && !assignment.Value.DescendantsAndSelf(InSameFunction).Any(read => IsSame(TargetSymbol(read), field));

        private static bool IsFollowed(IMethodSymbol method)
            => IsInSource(method) && IsNonVirtual(method) && !method.IsExtern && method is not { IsPartialDefinition: true, PartialImplementationPart: null };

        private static RetryFact.Effect SharedEffect(IOperation operation, OperationAnalysisContext analysis)
            => new(CallGraph.Caller(operation, analysis), operation.Syntax.GetLocation(), [], IsLocalByAny: true);

        private RetryFact.Effect AssignmentEffect(IOperation operation, IEnumerable<IOperation> targets, OperationAnalysisContext analysis)
            => targets.SelectMany(target => AssignedSymbols(target, analysis)).ToImmutableArray() is var symbols && symbols.Any(static symbol => symbol is null)
                ? SharedEffect(operation, analysis)
                : new(CallGraph.Caller(operation, analysis), operation.Syntax.GetLocation(), [.. symbols.OfType<ISymbol>()], IsLocalByAny: false);

        private IEnumerable<ISymbol?> AssignedSymbols(IOperation target, OperationAnalysisContext analysis)
            => SkipConversions(target) switch {
                IDeclarationExpressionOperation { Expression: var declaration } => AssignedSymbols(declaration, analysis),
                ITupleOperation { Elements: var elements } => elements.SelectMany(element => AssignedSymbols(element, analysis)),
                IDiscardOperation or IInterpolatedStringHandlerCreationOperation => [],
                IMemberReferenceOperation { Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } } member
                    when ContainingBody(member) is IConstructorBodyOperation
                        or IMethodBodyOperation { Syntax: AccessorDeclarationSyntax { RawKind: (int)SyntaxKind.InitAccessorDeclaration } } => [],
                IMemberReferenceOperation { Instance: var receiver } when IsCreatedPerInstance(receiver, analysis) => [],
                IArrayElementReferenceOperation { ArrayReference: var array } when IsCreatedPerInstance(array, analysis) => [],
                var value => [Variable(value)],
            };

        private bool IsCreatedPerInstance(IOperation? receiver, OperationAnalysisContext analysis)
            => receiver is not null && SkipConversions(receiver) is IFieldReferenceOperation {
                Field: var field, Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance },
            } read && ContainingBody(read) is IConstructorBodyOperation
            && host.Flow(analysis, read).Before(read, operation => operation is IFieldReferenceOperation use && IsSame(use.Field, field) && IsSameValue(read.Instance, use.Instance)
                && ExplicitParent(use) is not (IMemberReferenceOperation or IArrayElementReferenceOperation or IInvocationOperation)) is var (uses, fromEntry)
            && (fromEntry ? IsFresh(host.InitialValue(field, analysis.CancellationToken)) : !uses.IsEmpty)
            && uses.All(use => field.IsReadOnly && use is IFieldReferenceOperation { Parent: ISimpleAssignmentOperation { Parent: IExpressionStatementOperation } assignment }
                && assignment.Target == use && IsFresh(SkipConversions(assignment.Value)));

        private static bool IsFresh(IOperation? value) => value is IObjectCreationOperation or ICollectionExpressionOperation or IArrayCreationOperation;

        private ImmutableArray<ISymbol> LocalVariables(IOperation value, OperationAnalysisContext analysis)
            => SkipConversions(value) switch {
                IDeclarationExpressionOperation { Expression: var declaration } => Variable(declaration) is { } variable ? [variable] : [],
                var source when Variable(source) is { } variable
                    && (source is ILocalReferenceOperation
                        ? host.Flow(analysis, source).ReachingDefinitions(source)
                        : []) is var origins
                    && !origins.Any(static origin => origin is IFieldReferenceOperation or IPropertyReferenceOperation) => [variable, .. origins.Select(Variable).OfType<ISymbol>()],
                _ => [],
            };

        private bool IsCreation(IOperation operation, CancellationToken token)
            => operation switch {
                IObjectCreationOperation => _ownership.IsCreation(operation),
                IInvocationOperation { TargetMethod: var method } => IsOneOf(method, _nativeLoads)
                    || (_disposal.IsDisposable(method.ReturnType) && _ownership.IsNewInstance(operation, token)),
                IPropertyReferenceOperation => _ownership.IsNewResource(operation),
                _ => false,
            };
    }

    private sealed class Repetitions(CallGraph graph, ILookup<ISymbol, RetryFact.Effect> effects, Mutations mutations, CancellationToken token) {
        private readonly Dictionary<ISymbol, Location?> _sites = [with(SymbolEqualityComparer.Default)];
        private readonly Dictionary<ISymbol, bool> _contracts = [with(SymbolEqualityComparer.Default)];

        internal Location? Site(ISymbol root)
            => _sites.TryGetValue(root, out Location? site) ? site : _sites[root] = Find(root, dispatch: true);

        private Location? Find(ISymbol root, bool dispatch)
            => effects[root].Where(effect => effect.Leaves(root, root)).Select(static effect => effect.Site).OrderBy(static site => site.SourceSpan.Start).FirstOrDefault()
            ?? graph.Reached([(root, true)], static (_, _) => [true], mutations.IsLazyConstructor).Select(static row => row.Edge)
                .FirstOrDefault(edge => Repeats(edge, root, dispatch))?.Site;

        private bool Repeats(CallGraph.Edge edge, ISymbol root, bool dispatch) {
            token.ThrowIfCancellationRequested();
            return edge.Bodies.Any(body => effects[body].Any(effect => effect.Leaves(body, root)))
                || (dispatch && edge.Member is IMethodSymbol { IsAbstract: true } member && IsInSource(member) && AllImplementationsRepeat(member));
        }

        private bool AllImplementationsRepeat(IMethodSymbol member)
            => _contracts.TryGetValue(member, out bool repeats) ? repeats : _contracts[member] = graph.Implementations([member]).ToImmutableArray() is { IsEmpty: false } implementations
                && implementations.All(row => Find(CallGraph.Node(row.Method), dispatch: false) is not null);
    }

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) => [new AnalyzerAction.CompilationEnd(new Retries(host))];
}
