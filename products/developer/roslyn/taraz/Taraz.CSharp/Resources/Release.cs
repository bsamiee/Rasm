using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.ControlFlow;
using Taraz.CSharp.LanguageExt;
using Taraz.CSharp.Semantics;

namespace Taraz.CSharp.Resources;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TeardownConstructionRule() : CompilationStartAnalyzer(Descriptors.TeardownConstruction) {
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

    private const string TestFirst = "test `IsValueCreated` first";

    private const string KeepInField = "keep the value in a field the release can test";

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [new AnalyzerAction.Operation([OperationKind.PropertyReference], host.Table(static start => new LazyProperties(start)).ReleaseConstructions)];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnremovedHandlerRule() : CompilationStartAnalyzer(Descriptors.UnremovedHandler) {
    private closed record SubscriptionFact {
        internal sealed record Added(IEventSymbol Event, Location Site, ImmutableArray<ISymbol> Handlers) : SubscriptionFact;

        internal sealed record Removed(IEventSymbol Event, ISymbol Handler) : SubscriptionFact;

        internal sealed record Stored(IFieldSymbol Field, ISymbol Handler) : SubscriptionFact;
    }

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
}
