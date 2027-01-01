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

        private readonly INamedTypeSymbol? _libraryImport = host.Type("T:System.Runtime.InteropServices.LibraryImportAttribute");
        private readonly Disposal _disposal = host.Table(static start => new Disposal(start));
        private readonly Ownership _ownership = host.Table(static start => new Ownership(start));
        private readonly INamedTypeSymbol? _unit = LanguageExtSymbols.For(host).Unit;
        private readonly INamedTypeSymbol? _exception = host.Type(typeof(Exception));
        private readonly INamedTypeSymbol? _doesNotReturn = host.Type("T:System.Diagnostics.CodeAnalysis.DoesNotReturnAttribute");
        private readonly INamedTypeSymbol? _doesNotReturnIf = host.Type("T:System.Diagnostics.CodeAnalysis.DoesNotReturnIfAttribute");
        private readonly Mutations _mutations = Mutations.For(host);
        private readonly LanguageExtSymbols _package = LanguageExtSymbols.For(host);

        private readonly ImmutableArray<ISymbol> _checks = host.Members(
            $"O:{typeof(GC).FullName}.{nameof(GC.KeepAlive)}", "O:System.Threading.CancellationToken.ThrowIfCancellationRequested");

        private readonly ImmutableArray<ISymbol> _lazyReads = host.Members(
            $"P:{typeof(Lazy<>).FullName}.{nameof(Lazy<>.Value)}", "O:Microsoft.VisualStudio.Threading.AsyncLazy`1.GetValue", "O:Microsoft.VisualStudio.Threading.AsyncLazy`1.GetValueAsync");

        private readonly ImmutableArray<ISymbol> _weakCaches = host.Members(
            "O:System.Runtime.CompilerServices.ConditionalWeakTable`2.GetValue",
            "O:System.Runtime.CompilerServices.ConditionalWeakTable`2.GetOrCreateValue",
            "O:System.Runtime.CompilerServices.ConditionalWeakTable`2.GetOrAdd",
            "O:System.Runtime.CompilerServices.ConditionalWeakTable`2.TryAdd");

        internal override ImmutableArray<OperationKind> Kinds => s_kinds;

        protected override IEnumerable<RetryFact> Facts(IOperation operation, OperationAnalysisContext analysis)
            => Calls(operation, analysis).Select(static RetryFact (edge) => new RetryFact.Call(edge))
                .Concat(_mutations.RetriedArguments(operation).Select(argument => Retry(argument, analysis))
                    .Append(TransactionRetry(operation, analysis)).Append(EffectOf(operation, analysis)).OfType<RetryFact>());

        private IEnumerable<CallGraph.Edge> Calls(IOperation operation, OperationAnalysisContext analysis)
            => CallGraph.Instance(operation) is { } receiver && IsOneOf(TargetSymbol(operation), _lazyReads) && !IsInside<INameOfOperation>(operation)
                ? from creation in host.Flow(analysis, operation).LocalOrigins(receiver).OfType<IObjectCreationOperation>()
                  from edge in CallGraph.Edges(host, creation, analysis)
                  where edge.Taker is IMethodSymbol constructor && _mutations.IsLazyConstructor(constructor) && Mutations.TakesDelegate(constructor)
                  select edge with { Caller = CallGraph.Caller(operation, analysis), Taker = null }
                : CallGraph.Edges(host, operation, analysis);

        protected override IEnumerable<Diagnostic> Find(ImmutableArray<RetryFact> facts, CompilationAnalysisContext end) {
            Repetitions repetitions = new(
                new CallGraph(host, facts.OfType<RetryFact.Call>().Select(static fact => fact.Edge)),
                facts.OfType<RetryFact.Effect>().ToLookup(static effect => effect.Caller, SymbolEqualityComparer.Default), _mutations);
            return facts.OfType<RetryFact.Creation>().Select(static creation => creation.Finding).Concat(
                from callback in facts.OfType<RetryFact.Callback>()
                from site in callback.Targets.Select(CallGraph.Node).SelectMany(repetitions.Sites).Take(1)
                select Diagnostic.Create(
                    Descriptors.RetriedEffect, callback.Site, callback.Method, site.SourceTree!.GetText(end.CancellationToken).ToString(site.SourceSpan)));
        }

        private RetryFact? Retry(IArgumentOperation argument, OperationAnalysisContext analysis)
            => argument switch {
                { Parent: IInvocationOperation call } when _package.IsEffect(call.Type) && IsResultDiscarded(call) => null,
                { Parameter.Type.TypeKind: TypeKind.Delegate, Parent: { } call } when TargetSymbol(call) is { } target
                    => new RetryFact.Callback(argument.Syntax.GetLocation(), DisplayName(target), [.. CallGraph.Targets(host, argument.Value, analysis)]),
                { Parent: IInvocationOperation { TargetMethod: var method } }
                    when (method.ReturnType.SpecialType is SpecialType.System_Boolean || SymbolEqualityComparer.Default.Equals(method.ReturnType, argument.Parameter?.Type)
                            || Mutations.TakesDelegate(method))
                        && argument.Value.DescendantsAndSelf(InSameFunction).FirstOrDefault(value => IsCreation(value, analysis.CancellationToken)) is { } creation
                    => new RetryFact.Creation(Diagnostic.Create(Descriptors.RetriedEffect, argument.Syntax.GetLocation(), DisplayName(method), creation.Syntax)),
                _ => null,
            };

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
                        || (step is ISimpleAssignmentOperation { Target: IFieldReferenceOperation { Field: var cached } }
                            && ExplicitParent(step) is IConditionalOperation { Condition: var condition }
                            && (SkipConversions(condition) is IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, Operand: var operand }
                                ? SkipConversions(operand) : SkipConversions(condition))
                                is IPropertyReferenceOperation { Property.Name: nameof(ImmutableArray<>.IsDefault), Instance: IFieldReferenceOperation { Field: var tested } }
                            && IsSame(tested, cached))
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
                IExpressionStatementOperation { Operation: IInvocationOperation { TargetMethod: var mutator } call }
                    when _mutations.IsMutator(mutator) && IsCreatedPerInstance(mutator.IsExtensionMethod ? Receiver(call) : call.Instance, analysis.CancellationToken) => null,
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
                IExpressionStatementOperation { Operation: IIncrementOrDecrementOperation { Target: var target } } => AssignmentEffect(operation, [target], analysis),
                IAssignmentOperation {
                    Parent: not (IExpressionStatementOperation or IObjectOrCollectionInitializerOperation or IAnonymousObjectCreationOperation), Target: var target,
                } => AssignmentEffect(operation, [target], analysis),
                IVariableDeclaratorOperation { Initializer.Value: var value, Symbol: var variable }
                    when SkipConversions(value) is IInvocationOperation or IAwaitOperation && (variable.Name is "_" || IsSame(variable.Type, _unit)) => SharedEffect(operation, analysis),
                _ => null,
            };

        private static bool IsFollowed(IMethodSymbol method)
            => IsInSource(method) && IsNonVirtual(method) && !method.IsExtern && method is not { IsPartialDefinition: true, PartialImplementationPart: null };

        private static RetryFact.Effect SharedEffect(IOperation operation, OperationAnalysisContext analysis)
            => new(CallGraph.Caller(operation, analysis), operation.Syntax.GetLocation(), [], IsLocalByAny: true);

        private RetryFact.Effect AssignmentEffect(IOperation operation, IEnumerable<IOperation> targets, OperationAnalysisContext analysis)
            => targets.SelectMany(target => AssignedSymbols(target, analysis.CancellationToken)).ToImmutableArray() is var symbols && symbols.Any(static symbol => symbol is null)
                ? SharedEffect(operation, analysis)
                : new(CallGraph.Caller(operation, analysis), operation.Syntax.GetLocation(), [.. symbols.OfType<ISymbol>()], IsLocalByAny: false);

        private IEnumerable<ISymbol?> AssignedSymbols(IOperation target, CancellationToken token)
            => SkipConversions(target) switch {
                IDeclarationExpressionOperation { Expression: var declaration } => AssignedSymbols(declaration, token),
                ITupleOperation { Elements: var elements } => elements.SelectMany(element => AssignedSymbols(element, token)),
                IDiscardOperation or IInterpolatedStringHandlerCreationOperation => [],
                IMemberReferenceOperation { Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } } member
                    when ContainingBody(member) is IConstructorBodyOperation
                        or IMethodBodyOperation { Syntax: AccessorDeclarationSyntax { RawKind: (int)SyntaxKind.InitAccessorDeclaration } } => [],
                IPropertyReferenceOperation { Property.IsIndexer: true, Instance: var collection } when IsCreatedPerInstance(collection, token) => [],
                IArrayElementReferenceOperation { ArrayReference: var array } when IsCreatedPerInstance(array, token) => [],
                var value => [Variable(value)],
            };

        private bool IsCreatedPerInstance(IOperation? collection, CancellationToken token)
            => collection is not null && SkipConversions(collection) is IFieldReferenceOperation {
                Field: var field, Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance },
            } reference
            && ContainingBody(reference) is IConstructorBodyOperation body
            && host.InitialValue(field, token) is IObjectCreationOperation or ICollectionExpressionOperation or IArrayCreationOperation
            && !body.Descendants().Any(write => write is IFieldReferenceOperation { Field: var written } && IsSame(written, field) && IsWrite(write));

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
                IInvocationOperation { TargetMethod: var method } => (method.ReturnType.SpecialType is SpecialType.System_IntPtr && (method.GetDllImportData() is not null || FindAttribute(method, _libraryImport) is not null))
                    || (_disposal.IsDisposable(method.ReturnType) && _ownership.IsNewInstance(operation, token)),
                IPropertyReferenceOperation => _ownership.IsNewResource(operation),
                _ => false,
            };
    }

    private sealed class Repetitions(CallGraph graph, ILookup<ISymbol, RetryFact.Effect> effects, Mutations mutations) {
        internal IEnumerable<Location> Sites(ISymbol root)
            => EffectSites(root).Concat(graph.Reached([root], HasOnlyRepeatingImplementations, mutations.IsLazyConstructor).Select(static row => row.Site));

        private IEnumerable<Location> EffectSites(ISymbol root)
            => effects[root].Where(effect => effect.Leaves(root, root)).Select(static effect => effect.Site).OrderBy(static site => site.SourceSpan.Start)
                .Concat(graph.Reached([root], IsInSource, mutations.IsLazyConstructor)
                    .Where(row => row.Bodies.Any(body => effects[body].Any(effect => effect.Leaves(body, root)))).Select(static row => row.Site));

        private bool HasOnlyRepeatingImplementations(ISymbol member)
            => member is IMethodSymbol { IsAbstract: true } && IsInSource(member) && graph.Implementations([member]).ToImmutableArray() is { IsEmpty: false } implementations
                && implementations.All(row => EffectSites(CallGraph.Node(row.Method)).Any());
    }

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) => [new AnalyzerAction.CompilationEnd(new Retries(host))];
}
