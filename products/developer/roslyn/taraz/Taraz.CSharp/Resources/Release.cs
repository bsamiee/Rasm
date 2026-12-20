using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.ControlFlow;
using Taraz.CSharp.LanguageExt;
using Taraz.CSharp.Semantics;

namespace Taraz.CSharp.Resources;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TeardownConstructionRule() : CompilationStartAnalyzer(Descriptors.TeardownConstruction) {
    private const string TestFirst = "test `IsValueCreated` first";

    private const string KeepInField = "keep the value in a field the release can test";

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [new AnalyzerAction.Operation([OperationKind.PropertyReference], host.Table(static start => new LazyProperties(start)).ReleaseConstructions)];

    // --- [TABLES]

    private sealed class LazyProperties(CompilationStart host) {
        private readonly Disposal _runtime = host.Table(static start => new Disposal(start));
        private readonly LanguageExtSymbols _package = host.Table(static start => new LanguageExtSymbols(start));
        private readonly ImmutableArray<ISymbol> _values = host.Members(
            $"P:{typeof(Lazy<>).FullName}.{nameof(Lazy<>.Value)}", $"P:{typeof(ThreadLocal<>).FullName}.{nameof(ThreadLocal<>.Value)}");
        private readonly ImmutableArray<ISymbol> _valueTests = host.Members(
            $"P:{typeof(Lazy<>).FullName}.{nameof(Lazy<>.IsValueCreated)}", $"P:{typeof(ThreadLocal<>).FullName}.{nameof(ThreadLocal<>.IsValueCreated)}");
        private readonly ImmutableArray<ISymbol> _initializers = host.Members($"O:{typeof(LazyInitializer).FullName}.{nameof(LazyInitializer.EnsureInitialized)}");

        internal IEnumerable<Diagnostic> ReleaseConstructions(IOperation operation, OperationAnalysisContext analysis) {
            if (operation is not IPropertyReferenceOperation { Property: var property } read || IsWrite(read)
                || ReleaseName(read, analysis.ContainingSymbol) is not { } release)
                return [];

            bool isLazyValue = IsOneOf(property, _values);
            ImmutableArray<IFieldSymbol> fields = isLazyValue ? [] : [.. BackingFields(property, analysis.CancellationToken)];
            if (!isLazyValue && fields.IsEmpty) return [];

            DataFlow flow = host.Flow(read, analysis.GetControlFlowGraph(), analysis.CancellationToken);
            Diagnostic Describe(string remedy) => Diagnostic.Create(Descriptors.TeardownConstruction, read.Syntax.GetLocation(), read.Syntax, release, remedy);
            return isLazyValue
                ? flow.Guarded(read, (condition, outcome) => outcome && TestsValue(condition, read)) ? [] : [Describe(TestFirst)]
                : from field in fields
                  where !flow.Guarded(read, (condition, outcome) => IsSame(TypePatterns.NonNullSymbol(condition, outcome), field))
                  select Describe(field.IsImplicitlyDeclared ? KeepInField : $"release `{field.Name}` where it is set");
        }

        private bool TestsValue(IOperation condition, IPropertyReferenceOperation read)
            => SkipConversions(condition) is IPropertyReferenceOperation { Instance: { } owner, Property: var property } && IsOneOf(property, _valueTests)
            && read.Instance is { } instance && IsSame(ReferencedSymbol(owner), ReferencedSymbol(instance));

        private string? ReleaseName(IOperation read, ISymbol container)
            => container is IMethodSymbol { MethodKind: MethodKind.Destructor }
                or IMethodSymbol { Name: nameof(IDisposable.Dispose), Parameters: [{ Type.SpecialType: SpecialType.System_Boolean }] }
                || (container is IMethodSymbol method && _runtime.IsDispose(method))
                ? DisplayName(container)
                : Iterate(read.Parent, static ancestor => ancestor.Parent).OfType<IArgumentOperation>()
                    .Select(_package.ReleaseMethod).OfType<IMethodSymbol>().Select(DisplayName).FirstOrDefault();

        private IEnumerable<IFieldSymbol> BackingFields(IPropertySymbol property, CancellationToken token)
            => property.GetMethod is { } getter && DeclaredOperations.Block(host.Declaration(getter, token)) is { } block
                ? (block.Operations switch {
                    [IConditionalOperation { Condition: var condition, WhenTrue: var whenTrue, WhenFalse: null }, .. var rest] when !rest.IsEmpty
                        => AssignmentTargets(whenTrue, TypePatterns.NonNullSymbol(condition, outcome: false))
                            .Concat(AlwaysExits(whenTrue) ? rest.SelectMany(step => AssignmentTargets(step, TypePatterns.NonNullSymbol(condition, outcome: true))) : []),
                    _ => SingleOperation(block) switch {
                        ICoalesceAssignmentOperation { Target: var target } => [target],
                        ICoalesceOperation { Value: var stored, WhenNull: var creation } => AssignmentTargets(creation, ReferencedSymbol(stored)),
                        IConditionalOperation { Condition: var condition, WhenTrue: var whenTrue, WhenFalse: var whenFalse }
                            => AssignmentTargets(whenTrue, TypePatterns.NonNullSymbol(condition, outcome: false))
                                .Concat(AssignmentTargets(whenFalse, TypePatterns.NonNullSymbol(condition, outcome: true))),
                        IInvocationOperation call when IsOneOf(call.TargetMethod, _initializers) && Argument(call, 0) is { } target => [target],
                        _ => [],
                    },
                }).OfType<IFieldReferenceOperation>().Where(static target => target.Instance is null or IInstanceReferenceOperation).Select(static target => target.Field)
                : [];

        private static IEnumerable<IOperation> AssignmentTargets(IOperation? value, ISymbol? variable)
            => value?.DescendantsAndSelf(static part => part is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).OfType<ISimpleAssignmentOperation>().Select(static assignment => assignment.Target)
                .Where(target => IsSame(ReferencedSymbol(target), variable)) ?? [];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class FinalizerDisposeRule() : CompilationStartAnalyzer(Descriptors.FinalizerDispose) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [new AnalyzerAction.Operation([OperationKind.Invocation, OperationKind.MethodReference], host.Table(static start => new Finalizers(start)).Find)];

    // --- [TABLES]

    private sealed class Finalizers(CompilationStart host) {
        private readonly Ownership _ownership = host.Table(static start => new Ownership(start));
        private readonly INamedTypeSymbol? _critical = host.Type("T:System.Runtime.ConstrainedExecution.CriticalFinalizerObject");

        internal IEnumerable<Diagnostic> Find(IOperation operation, OperationAnalysisContext analysis)
            => analysis.ContainingSymbol is IMethodSymbol { Name: nameof(IDisposable.Dispose), Parameters: [{ Type.SpecialType: SpecialType.System_Boolean } disposing] } method
                && (ReleasedReceiver(operation) is not null || Helpers(operation).Any())
                && OverriddenMembersAndSelf(method).Last().ContainingType is { } root && FinalizableTypes(method.ContainingType).Any(type => InheritsFrom(type, root))
                && !Iterate(operation, static ancestor => ancestor.Parent).Any(ancestor => ancestor is IInvocationOperation && ancestor.Descendants().Any(read
                    => IsSame(Variable(read), disposing) && !(ExplicitParent(read) is IArgumentOperation { Parent: IInvocationOperation { TargetMethod: var callee } }
                        && OverriddenMembersAndSelf(method).Any(overridden => IsSame(overridden, callee)))))
                && TargetSymbol(operation) is { } target && host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                && !flow.Guarded(operation, (condition, outcome) => outcome && IsSame(Variable(SkipConversions(condition)), disposing))
                && ReleasedMembers(operation, flow)
                    .Where(member => !flow.Guarded(member, (condition, outcome) => outcome && IsSame(Variable(SkipConversions(condition)), disposing)))
                    .Concat(
                        from body in TraverseBreadthFirst<IMethodSymbol>(
                                Helpers(operation), helper => host.Declaration(helper, analysis.CancellationToken)?.Descendants().SelectMany(Helpers) ?? [], SymbolEqualityComparer.Default)
                            .Select(helper => host.Declaration(helper, analysis.CancellationToken)).OfType<IMethodBodyOperation>()
                        let graph = ControlFlowGraph.Create(body, analysis.CancellationToken)
                        from step in body.Descendants()
                        where ReleasedReceiver(step) is not null
                        from member in ReleasedMembers(step, host.Flow(step, graph, analysis.CancellationToken))
                        select member).FirstOrDefault() is { } released
                    ? [Diagnostic.Create(Descriptors.FinalizerDispose, operation.Syntax.GetLocation(), DisplayName(target), released.Member.Name, disposing.Name)]
                    : [];

        private IEnumerable<IMemberReferenceOperation> ReleasedMembers(IOperation operation, DataFlow flow)
            => ReleasedReceiver(operation) is { } receiver
                ? TraverseBreadthFirst([receiver], value => flow.ReachingDefinitions(value).SelectMany(origin => Owners(origin).Prepend(origin)))
                    .OfType<IMemberReferenceOperation>().Where(static reference => reference is {
                        Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, Member: IFieldSymbol or IPropertySymbol,
                    })
                : [];

        private IOperation? ReleasedReceiver(IOperation operation)
            => operation switch {
                IInvocationOperation call when _ownership.IsRelease(call.TargetMethod) => Receiver(call),
                IMethodReferenceOperation { Method: var method, Instance: var instance } when _ownership.IsRelease(method) => instance,
                _ => null,
            } is { Type: { IsReferenceType: true } type } receiver && FinalizableTypes(type).Any() && !InheritsFrom(type, _critical) ? receiver : null;

        private static IEnumerable<IMethodSymbol> Helpers(IOperation operation)
            => operation is IInvocationOperation { Instance: IInstanceReferenceOperation, TargetMethod: var helper } && IsNonVirtual(helper) ? [helper] : [];

        private static IEnumerable<ITypeSymbol> FinalizableTypes(ITypeSymbol type)
            => BaseTypesAndSelf(type).Where(static ancestor => ancestor.SpecialType is not SpecialType.System_Object && ancestor.GetMembers(WellKnownMemberNames.DestructorName)
                .Any(static member => member is IMethodSymbol { MethodKind: MethodKind.Destructor } or IMethodSymbol { IsOverride: true, Parameters: [] }));

        private IEnumerable<IOperation> Owners(IOperation origin)
            => origin switch {
                IMemberReferenceOperation { Instance: { } owner and not IInstanceReferenceOperation } => [owner],
                IInvocationOperation call when Receiver(call) is { } source && _ownership.ContainsDisposable(source.Type) => [source],
                IParameterReferenceOperation { Parameter.ContainingSymbol: var function }
                    when FirstAncestor<IAnonymousFunctionOperation>(origin, ancestor => IsSame(ancestor.Symbol, function)) is { } lambda
                        && DeclaredOperations.DelegateArgument(lambda) is { Parent: IInvocationOperation call } && Receiver(call) is { } source
                        && _ownership.ContainsDisposable(source.Type) => [source],
                _ => [],
            };
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnremovedHandlerRule() : CompilationStartAnalyzer(Descriptors.UnremovedHandler) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Disposal runtime = host.Table(static start => new Disposal(start));
        ImmutableArray<ISymbol> scoped = host.Members(MemberRole.ScopedLifetime);
        ImmutableArray<ISymbol> processWide = host.Members(MemberRole.ProcessLifetime);
        ImmutableArray<ISymbol> weakEvents = host.Members("E:System.Windows.Input.CommandManager.RequerySuggested");
        return [
            new AnalyzerAction.NamedType(type => !type.IsStatic && !BaseTypesAndSelf(type).Any(ancestor => IsOneOf(ancestor, processWide))
                && (runtime.IsDisposable(type) || BaseTypesAndSelf(type).Concat(type.AllInterfaces).Any(contract => IsOneOf(contract, scoped)))
                    ? new Subscriptions(host, type, weakEvents)
                    : null),
        ];
    }

    // --- [MODELS]

    private closed record SubscriptionFact {
        internal sealed record Added(IEventSymbol Event, Location Site, ImmutableArray<ISymbol> Handlers) : SubscriptionFact;

        internal sealed record Removed(IEventSymbol Event, ISymbol Handler) : SubscriptionFact;

        internal sealed record Stored(IFieldSymbol Field, ISymbol Handler) : SubscriptionFact;
    }

    // --- [SERVICES]

    private sealed class Subscriptions(CompilationStart host, INamedTypeSymbol owner, ImmutableArray<ISymbol> weakEvents)
        : ScopeAnalyzer<SubscriptionFact, SymbolAnalysisContext> {
        internal override ImmutableArray<OperationKind> Kinds => [OperationKind.EventAssignment];

        protected override IEnumerable<SubscriptionFact> Facts(IOperation operation, OperationAnalysisContext analysis)
            => operation is IEventAssignmentOperation assignment && StaticEvent(assignment) is { } raised && !IsOneOf(raised, weakEvents)
                && IsSame(analysis.ContainingSymbol.ContainingType, owner)
                && host.Flow(assignment, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                && Handlers(assignment, flow) is { IsEmpty: false } handlers && handlers.All(static handler => handler is not null)
                    ? (assignment.Adds, handlers) switch {
                        (true, _) => [
                            .. from field in flow.ReachingDefinitions(assignment.HandlerValue).Select(Handler).OfType<IFieldSymbol>()
                               let values = StoredHandlers(field, Root(assignment), flow)
                               where values.Length is 1
                               from handler in values.OfType<ISymbol>()
                               where !IsSame(handler, field)
                               select new SubscriptionFact.Stored(field, handler),
                            new SubscriptionFact.Added(raised, assignment.Syntax.GetLocation(), [.. handlers.OfType<ISymbol>()]),
                        ],
                        (false, [{ } handler]) when !IsReadded(assignment, raised, handler, flow) => [new SubscriptionFact.Removed(raised, handler)],
                        _ => [],
                    }
                    : [];

        protected override IEnumerable<Diagnostic> Find(ImmutableArray<SubscriptionFact> facts, SymbolAnalysisContext end) {
            ILookup<ISymbol, ISymbol> stored = facts.OfType<SubscriptionFact.Stored>()
                .ToLookup(static ISymbol (fact) => fact.Field, static fact => fact.Handler, SymbolEqualityComparer.Default);
            ILookup<ISymbol, ISymbol> removed = (
                from fact in facts.OfType<SubscriptionFact.Removed>()
                from handler in stored[fact.Handler].Prepend(fact.Handler)
                select (fact.Event, Handler: handler)).ToLookup(static ISymbol (row) => row.Event, static row => row.Handler, SymbolEqualityComparer.Default);
            return from fact in facts.OfType<SubscriptionFact.Added>()
                   where fact.Handlers.Any(handler => !removed[fact.Event].Contains(handler, SymbolEqualityComparer.Default))
                   select Diagnostic.Create(Descriptors.UnremovedHandler, fact.Site, DisplayName(fact.Event), owner.Name);
        }

        private static IEventSymbol? StaticEvent(IEventAssignmentOperation assignment) => assignment.EventReference is IEventReferenceOperation { Event: { IsStatic: true } raised } ? raised : null;

        private static bool IsReadded(IEventAssignmentOperation removal, IEventSymbol raised, ISymbol handler, DataFlow flow)
            => !flow.Exits(removal, step => step is IEventAssignmentOperation { Adds: true } added && IsSame(StaticEvent(added), raised)
                && Handlers(added, flow) is [{ } other] && IsSame(other, handler));

        private static ImmutableArray<ISymbol?> Handlers(IEventAssignmentOperation assignment, DataFlow flow)
            => [
                .. flow.ReachingDefinitions(assignment.HandlerValue)
                    .SelectMany(origin => Handler(origin) is IFieldSymbol field ? StoredHandlers(field, origin, flow) : [Handler(origin)]),
            ];

        private static ImmutableArray<ISymbol?> StoredHandlers(IFieldSymbol field, IOperation site, DataFlow flow)
            => flow.Before(site, step => step is ISimpleAssignmentOperation write && IsSame(Handler(write.Target), field)) switch {
                ( { IsEmpty: false } writes, false) => [.. writes.OfType<ISimpleAssignmentOperation>()
                    .SelectMany(write => flow.ReachingDefinitions(write.Value)).Select(Handler).Distinct(SymbolEqualityComparer.Default)],
                _ => [field],
            };

        private static ISymbol? Handler(IOperation origin)
            => origin switch {
                IMemberReferenceOperation {
                    Member: { IsStatic: false } and (IMethodSymbol or IFieldSymbol) and var member,
                    Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance },
                } => member,
                IAnonymousFunctionOperation { Symbol: { IsStatic: false } function, Body: var body }
                    when body.Descendants().Any(static step => step is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }) => function,
                _ => null,
            };
    }
}
