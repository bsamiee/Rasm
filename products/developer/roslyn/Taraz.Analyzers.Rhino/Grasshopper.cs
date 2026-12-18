using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Analyzers.Rhino;

// --- [SERVICES] ------------------------------------------------------------------------

file sealed record SolverReads(Host Host, CallGraph Graph, GrasshopperSdk Grasshopper, RhinoSdk Rhino, IPropertySymbol Threading, IFieldSymbol Interface) : Ledger {
    private enum Mode {
        Inherited,
        Worker,
        Ui,
    }
    private readonly ConcurrentDictionary<ISymbol, ImmutableArray<Mode>> _modes = new(SymbolEqualityComparer.Default);
    private readonly ImmutableArray<ISymbol> _uiEffects = Host.Configured("taraz.ui_effects");
    private readonly ImmutableArray<ISymbol> _deferred = Host.Members("O:LanguageExt.IO.lift", "O:LanguageExt.IO.liftAsync", "O:LanguageExt.IO.liftVAsync");

    internal override ImmutableArray<OperationKind> Kinds => CallGraph.s_kinds;

    internal override void See(IOperation found, OperationAnalysisContext analysis) => Graph.See(found, analysis);

    internal void Collect(OperationBlockAnalysisContext analysis) {
        if (analysis.OwningSymbol is not IMethodSymbol method || (method.MethodKind is not MethodKind.Constructor
                && !Overridden(method).Any(held => Among(held, Grasshopper.Hooks)))
            || analysis.OperationBlocks.FirstOrDefault() is not { } body
            || !Root(body).Descendants().Any(Sets))
            return;

        Flow flow = Host.Flow(body, analysis.GetControlFlowGraph(body), analysis.CancellationToken);
        (ImmutableArray<IOperation> writes, bool inherited) = flow.Before(Root(body), Sets);
        _modes.TryAdd(Declaration(method), [
            .. writes.Select(set => Chosen(flow, set, analysis.CancellationToken))
                .Concat(inherited || writes.IsEmpty ? [Mode.Inherited] : []).Distinct(),
        ]);
    }

    internal override void Close(CompilationAnalysisContext end) {
        ImmutableArray<(INamedTypeSymbol Type, IMethodSymbol Method)> solves = [.. Graph.Implementations(Grasshopper.Processes)];
        ImmutableArray<ISymbol> progress = [.. Graph.Given(taker => Among(taker, Grasshopper.AnimationProgress))];
        ImmutableHashSet<ISymbol> reachable = Graph.Reached(solves.Select(static row => row.Method).Concat(progress), static _ => true, static _ => false)
            .SelectMany(static row => row.Bodies).ToImmutableHashSet(SymbolEqualityComparer.Default);
        ImmutableArray<ISymbol> roots = [
            .. solves.Where(row => !Interfaced(row.Type, end)).Select(static row => row.Method),
            .. progress,
            .. Graph.Given(taker => Among(taker, Rhino.Backgrounds)).Where(body => reachable.Contains(CallGraph.Node(body))),
        ];
        foreach (Diagnostic finding in (
            from site in Graph.Reached(roots, held => Reading(held) is not null, Dispatched, Deferred).Select(static row => row.Site)
            group site by site.SyntaxTree into tree
            let model = end.Compilation.GetSemanticModel(tree.Key)
            from node in tree.Select(site => site.GetSyntax(end.CancellationToken)).Distinct()
            select Found(model.GetOperation(node, end.CancellationToken))).OfType<Diagnostic>())
            end.ReportDiagnostic(finding);
    }

    private Diagnostic? Found(IOperation? read)
        => read is not null && Target(read) is { } member && Reading(member) is { } what
            && !(Consumer(read) is { } outer && Target(outer) is { } wider && Reading(wider) is not null)
            ? Diagnostic.Create(Descriptors.s_uiThreadRead, read.Syntax.GetLocation(), member.Name, what)
            : null;

    // --- [MODES]

    private bool Sets(IOperation held)
        => held switch {
            ISimpleAssignmentOperation { Target: var target } => Threaded(target),
            IDeconstructionAssignmentOperation { Target: var target } => Writes(target),
            _ => false,
        } && Own(held);

    private bool Threaded(IOperation target)
        => target is IPropertyReferenceOperation { Property: var property, Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } }
        && Same(property, Threading);

    private bool Writes(IOperation target)
        => target is ITupleOperation { Elements: var elements } ? elements.Any(Writes) : Threaded(target);

    private IOperation? AssignedValue(IOperation target, IOperation value)
        => (target, Stripped(value)) switch {
            (ITupleOperation { Elements: var targets }, ITupleOperation { Elements: var values }) when targets.Length == values.Length
                => targets.Zip(values, AssignedValue).OfType<IOperation>().LastOrDefault(),
            _ => Threaded(target) ? value : null,
        };

    private Mode Chosen(Flow flow, IOperation set, CancellationToken token)
        => set is IAssignmentOperation { Target: var target, Value: var given }
            && AssignedValue(target, given) is { } value && flow.Origins(value) is { IsEmpty: false } origins
            && origins.All(origin => Settled(origin, token) is { HasValue: true, Value: var mode } && Equals(mode, Interface.ConstantValue))
            ? Mode.Ui : Mode.Worker;

    private static Optional<object?> Settled(IOperation origin, CancellationToken token)
        => origin switch {
            { ConstantValue.HasValue: true } => origin.ConstantValue,
            IFieldReferenceOperation { Field: { IsStatic: true, IsReadOnly: true, DeclaringSyntaxReferences: [var declared] }, SemanticModel: { } model }
                when declared.SyntaxTree == model.SyntaxTree && declared.GetSyntax(token) is VariableDeclaratorSyntax { Initializer.Value: var value }
                => model.GetConstantValue(value, token),
            _ => default,
        };

    private ImmutableArray<Mode> Modes(IMethodSymbol method) => _modes.TryGetValue(Declaration(method), out ImmutableArray<Mode> held) ? held : [Mode.Inherited];

    private bool Interfaced(INamedTypeSymbol type, CompilationAnalysisContext end)
        => Grasshopper.Hooks
            .Select(hook => Bases(type).SelectMany(owner
                => owner.GetMembers(hook.Name)).OfType<IMethodSymbol>().FirstOrDefault(method => Overridden(method).Any(held => Same(held, hook))))
            .OfType<IMethodSymbol>()
            .Aggregate(
                type.InstanceConstructors.All(made => Constructed(made, end, [with(SymbolEqualityComparer.Default)])),
                (mode, hook) => Modes(hook).All(written => written is Mode.Ui || (written is Mode.Inherited && mode)));

    private bool Constructed(IMethodSymbol made, CompilationAnalysisContext end, ImmutableHashSet<ISymbol> seen)
        => !seen.Contains(Declaration(made))
        && Modes(made).All(mode => mode is Mode.Ui
            || (mode is Mode.Inherited && Chained(made, end) is { } next && Constructed(next, end, seen.Add(Declaration(made)))));

    private static IMethodSymbol? Chained(IMethodSymbol made, CompilationAnalysisContext end)
        => made.DeclaringSyntaxReferences
            .Select(reference => reference.GetSyntax(end.CancellationToken) switch {
                ConstructorDeclarationSyntax { Initializer: { } initializer } => initializer,
                TypeDeclarationSyntax { BaseList.Types: var types } => types.OfType<PrimaryConstructorBaseTypeSyntax>().FirstOrDefault(),
                _ => (SyntaxNode?)null,
            })
            .OfType<SyntaxNode>()
            .Select(node => end.Compilation.GetSemanticModel(node.SyntaxTree).GetSymbolInfo(node, end.CancellationToken).Symbol)
            .OfType<IMethodSymbol>()
            .FirstOrDefault()
        ?? made.ContainingType.BaseType?.InstanceConstructors.FirstOrDefault(static held => held.Parameters.IsEmpty);

    // --- [READS]

    private string? Reading(ISymbol member)
        => member switch {
            IMethodSymbol { MethodKind: MethodKind.AnonymousFunction or MethodKind.LocalFunction } => null,
            _ when Dispatched(member) || Among(member, Rhino.Headless) => null,
            { ContainingType: var owner } when Rhino.Document is { } document && Derives(owner, document) => "the Rhino document",
            _ when Rhino.EtoMember(member) => "an Eto control",
            { ContainingType: var owner } when Rhino.InterfaceType(owner) => "a Rhino UI member",
            { ContainingType: var owner } when Same(owner, Rhino.App) && Shown(Typed(member)) => "a `RhinoApp` UI member",
            _ => null,
        };

    private bool Shown(ITypeSymbol? type) => Rhino.InterfaceType(type) || (Rhino.Control is { } control && Derives(type, control));

    private bool Dispatched(ISymbol held) => Among(held, Rhino.Dispatchers);

    private bool Deferred(CallGraph.Edge edge) => Among(edge.Consumer, _uiEffects) && Among(edge.Taker, _deferred);

    private static bool Own(IOperation held)
        => held is not (IAnonymousFunctionOperation or ILocalFunctionOperation)
        && Ancestor<IOperation>(held, static outer => outer is IAnonymousFunctionOperation or ILocalFunctionOperation) is null;
}

file sealed record Harvest(OperationKind Kind) : Ledger {
    private readonly ConcurrentBag<ISymbol?> _registered = [];
    private readonly ConcurrentDictionary<ISymbol, byte> _factories = new(DeclarationComparer.s_shared);
    private readonly ConcurrentBag<(ISymbol Member, Diagnostic Finding)> _exported = [];

    internal override ImmutableArray<OperationKind> Kinds { get; } = [Kind];

    internal void Export(ISymbol member, Diagnostic finding) {
        if (Containers(member).TakeWhile(static owner => owner is not INamespaceSymbol).All(static owner => owner.DeclaredAccessibility is Accessibility.Public))
            _exported.Add((member, finding));
    }

    internal void Register(IEnumerable<IOperation> origins) {
        foreach (IOperation origin in origins) _registered.Add(Binding(origin));
    }

    private static ISymbol? Binding(IOperation operation)
        => operation switch {
            ITypeOfOperation held => held.TypeOperand,
            IMethodReferenceOperation reference => reference.Method,
            _ => null,
        };

    internal override void See(IOperation found, OperationAnalysisContext analysis) {
        if (Binding(found) is (INamedTypeSymbol { IsGenericType: true, IsUnboundGenericType: false } or IMethodSymbol { ContainingType.IsGenericType: true }) and var member
            && Chain(found.Parent, static held => held.Parent).FirstOrDefault(static held => held is not (IConversionOperation or IDelegateCreationOperation
                or ISwitchExpressionArmOperation or ISwitchExpressionOperation or IConditionalOperation or IParenthesizedOperation)) is IReturnOperation)
            _factories.TryAdd(member, 0);
    }

    internal override void Close(CompilationAnalysisContext end) {
        if (_exported.IsEmpty) return;
        ImmutableHashSet<ISymbol> direct = _registered.OfType<ISymbol>().ToImmutableHashSet(DeclarationComparer.s_shared);
        bool indirect = _registered.Any(static held => held is null);
        foreach ((ISymbol member, Diagnostic finding) in _exported)
            if (!direct.Contains(member) && !(indirect && _factories.ContainsKey(member))) end.ReportDiagnostic(finding);
    }
}

file sealed record CallsIn(
    CallGraph Graph,
    Func<IEnumerable<ISymbol>> Roots,
    Func<ISymbol, bool> Targets,
    Func<ISymbol, bool> Stops,
    Func<SyntaxReference, ISymbol, CompilationAnalysisContext, Diagnostic?> Find) : Ledger {
    internal override ImmutableArray<OperationKind> Kinds => CallGraph.s_kinds;

    internal override void See(IOperation found, OperationAnalysisContext analysis) => Graph.See(found, analysis);

    internal override void Close(CompilationAnalysisContext end) {
        foreach (Diagnostic diagnostic in (
            from reached in Graph.Reached(Roots(), Targets, Stops)
            group reached by (reached.Site.SyntaxTree, reached.Site.Span) into site
            let evidence = site.OrderBy(static row => Label(Enclosing(row.Root)), StringComparer.Ordinal).First()
            select Find(evidence.Site, evidence.Root, end)).OfType<Diagnostic>())
            end.ReportDiagnostic(diagnostic);
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class UiThreadReadRule() : RuleSource(Descriptors.s_uiThreadRead) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        if (host.Table(static held => new GrasshopperSdk(held)) is not { Processes.IsEmpty: false, Threading: [IPropertySymbol threading, ..], InterfaceThread: { } single } sdk)
            return [];

        SolverReads reads = new(host, host.Table(static held => new CallGraph(held)), sdk, host.Table(static held => new RhinoSdk(held)), threading, single);
        return [new Rule.Assembly(() => reads), new Rule.Body(reads.Collect)];
    }
}

public sealed class UiThreadSolveRule() : RuleSource(Descriptors.s_uiThreadSolve) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        GrasshopperSdk grasshopper = host.Table(static held => new GrasshopperSdk(held));
        RhinoSdk rhino = host.Table(static held => new RhinoSdk(held));
        return grasshopper.Waits is [var wait, ..] ? [
            new Rule.Assembly(() => {
                CallGraph graph = host.Table(static held => new CallGraph(held));
                return new CallsIn(
                    graph,
                    () => graph.Implementations(rhino.RunCommand).Select(static row => row.Method)
                        .Concat(graph.Given(member => (member is IEventSymbol && rhino.EtoMember(member)) || Among(member, rhino.Dispatchers))),
                    member => Among(member, grasshopper.Waits),
                    member => Among(member, rhino.Backgrounds),
                    (site, root, _) => Diagnostic.Create(Descriptors.s_uiThreadSolve, Location.Create(site.SyntaxTree, site.Span), Label(wait), Label(Enclosing(root))));
            }),
        ] : [];
    }
}

public sealed class DroppedTreeEditRule() : RuleSource(Descriptors.s_droppedTreeEdit) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
        => [
            new Rule.Call(host.Table(static held => new GrasshopperSdk(held)).TreeEdits, static (found, analysis) => {
                if (found is IInvocationOperation call && Discarded(call))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_droppedTreeEdit,
                        Named(call), call.TargetMethod.Name, call.TargetMethod.ReturnType.ToDisplayString(s_shown)));
            }),
        ];
}

public sealed class MutatedInputRule() : RuleSource(Descriptors.s_mutatedInput) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        GrasshopperSdk grasshopper = host.Table(static held => new GrasshopperSdk(held));
        RhinoSdk rhino = host.Table(static held => new RhinoSdk(held));
        if (grasshopper.DataAccess is null || rhino.Geometry is not { } geometry)
            return [];

        ImmutableHashSet<ISymbol> reads = grasshopper.Reads.Keys.Concat(host.Members(
            "O:Grasshopper2.Components.IDataAccess.GetItem", "O:Grasshopper2.Components.IDataAccess.GetIPears", "O:Grasshopper2.Components.IDataAccess.GetPears",
            "O:Grasshopper2.Components.IDataAccess.GetItemWithTypeAssistant", "O:Grasshopper2.Components.IDataAccess.GetItemWithCurveAssistant",
            "O:Grasshopper2.Components.IDataAccess.GetItemWithSurfaceAssistant")).Select(Declaration).ToImmutableHashSet(SymbolEqualityComparer.Default);
        ImmutableArray<ISymbol> views = host.Members([
            "O:Grasshopper2.Data.IPear.Item", "O:Grasshopper2.Data.Pear`1.Item", "P:Grasshopper2.Data.ITwig.Item(System.Int32)", "P:Grasshopper2.Data.Twig`1.Item(System.Int32)",
            "P:Grasshopper2.Data.Twig`1.Items", "P:Grasshopper2.Data.Twig`1.NonNullItems", "P:Grasshopper2.Data.Twig`1.Pears", "P:Grasshopper2.Data.Twig`1.NonNullPears",
            .. from tree in ImmutableArray.Create("ITree", "Tree`1")
               from view in ImmutableArray.Create("Twigs", "Items", "Pears", "AllTwigs", "AllItems", "NonNullItems", "AllPears", "NonNullPears")
               select $"P:Grasshopper2.Data.{tree}.{view}",
            "O:Grasshopper2.Data.ITwig.ItemAt", "O:Grasshopper2.Data.ITwig.ToPearArray", "O:Grasshopper2.Data.Twig`1.ItemAt",
            "O:Grasshopper2.Data.Twig`1.ToItemArray", "O:Grasshopper2.Data.Twig`1.ToPearArray",
        ]);
        IOperation? Forward(IOperation held)
            => held switch {
                IVariableDeclaratorOperation { Parent: IForEachLoopOperation { Collection: var items } } => items,
                IArrayElementReferenceOperation { ArrayReference: var items } => items,
                IPropertyReferenceOperation { Instance: { } items, Property: var property } when Fulfilled(property).Any(member => Among(member, views)) => items,
                IInvocationOperation { Instance: { } items, TargetMethod: var method } when Fulfilled(method).Any(member => Among(member, views)) => items,
                _ => null,
            };

        void Report(IOperation operation, IOperation receiver, ISymbol edited, OperationAnalysisContext analysis) {
            IMethodSymbol? read = host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken).Origins(receiver, Forward)
                .OfType<IArgumentOperation>().Where(static argument => argument.Parameter?.RefKind is RefKind.Out)
                .Select(static argument => argument.Parent).OfType<IInvocationOperation>().Select(static call => call.TargetMethod)
                .FirstOrDefault(method => Fulfilled(method).Any(member => reads.Contains(Declaration(member))));
            if (read is not null)
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_mutatedInput, Named(operation), edited.Name, read.Name));
        }

        return [
            new Rule.Call(rhino.GeometryEdits, (found, analysis) => {
                if (found is IInvocationOperation { Instance: { } receiver } call)
                    Report(call, receiver, call.TargetMethod, analysis);
            }),
            new Rule.Operation([OperationKind.PropertyReference], (found, analysis) => {
                if (found is IPropertyReferenceOperation { Instance: { } receiver, Property: var property }
                    && Shipped(property, geometry) && Derives(receiver.Type, geometry) && Written(found))
                    Report(found, receiver, property, analysis);
            }),
        ];
    }
}

public sealed class UnbudgetedParallelRule() : RuleSource(Descriptors.s_unbudgetedParallel) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
        => host.Table(static held => new GrasshopperSdk(held)) is { Processes.IsEmpty: false, Parallels.IsEmpty: false } grasshopper
            ? [new Rule.Assembly(() => {
                CallGraph graph = host.Table(static held => new CallGraph(held));
                return new CallsIn(
                    graph, () => graph.Implementations(grasshopper.Processes).Select(static row => row.Method), member => Among(member, grasshopper.Parallels), static _ => false,
                    static (site, _, end) => end.Compilation.GetSemanticModel(site.SyntaxTree)
                        .GetOperation(site.GetSyntax(end.CancellationToken), end.CancellationToken) is IInvocationOperation call
                        ? Diagnostic.Create(Descriptors.s_unbudgetedParallel, Named(call), Label(call.TargetMethod)) : null);
            })]
            : [];
}

public sealed class UnstoredObjectRule() : RuleSource(Descriptors.s_unstoredObject) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        if (host.Table(static held => new GrasshopperSdk(held)) is not { DocumentObject: { } stored, Reader: { } reader, Stores: [IMethodSymbol store, ..] } sdk) return [];

        Harvest hosts = new(OperationKind.TypeOf);
        return [
            new Rule.Assembly(() => hosts),
            new Rule.Call(sdk.Restorations, (found, analysis) => {
                if (found is not IInvocationOperation call || Argument(call, 0) is not { } type) return;
                Flow flow = host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken);
                ImmutableArray<IOperation> origins = flow.Origins(type);
                hosts.Register(origins.SelectMany(origin => origin is IInvocationOperation made && Among(made.TargetMethod, sdk.Constructions)
                    && made.Instance is { } definition ? flow.Origins(definition) : [origin]));
                if (origins.Any(sdk.OpenType))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_unstoredObject, type.Syntax.GetLocation(), type.Syntax));
            }),
            new Rule.Type(start => {
                if (start.Symbol is not INamedTypeSymbol { TypeKind: TypeKind.Class, IsAbstract: false } made || !made.AllInterfaces.Any(face => Same(face, stored)))
                    return;

                bool AcceptsReader(ITypeSymbol type)
                    => ((CSharpCompilation)host.Compilation).ClassifyConversion(reader, type) is { IsIdentity: true } or { IsImplicit: true, IsReference: true };

                ConcurrentDictionary<ISymbol, IMethodSymbol> chained = new(SymbolEqualityComparer.Default);
                ConcurrentBag<IMethodSymbol> incomplete = [];
                start.RegisterOperationBlockAction(body => {
                    if (body.OwningSymbol is not IMethodSymbol method || !Same(method.ContainingType, made)
                        || body.OperationBlocks.FirstOrDefault() is not { } block)
                        return;

                    if (method.MethodKind is MethodKind.Constructor && method.Parameters.Any(parameter => AcceptsReader(parameter.Type))
                        && Root(block) is IConstructorBodyOperation { Initializer: { } initializer }
                        && initializer.DescendantsAndSelf().OfType<IInvocationOperation>().FirstOrDefault(static call
                            => call.TargetMethod.MethodKind is MethodKind.Constructor) is { } call
                        && call.Arguments.Any(argument => argument.Parameter is { Type: var type } && AcceptsReader(type)
                            && Chain(argument.Value, static value
                                => value is IConversionOperation { OperatorMethod: null, Conversion.IsReference: true, Operand: var operand } ? operand : null)
                                .Last() is IParameterReferenceOperation { Parameter: var supplied }
                            && AcceptsReader(supplied.Type) && Same(supplied.ContainingSymbol, method)))
                        chained.TryAdd(Declaration(method), call.TargetMethod);

                    if (method.IsOverride && Overridden(method).Any(held => Same(held, store))) {
                        Flow flow = host.Flow(block, body.GetControlFlowGraph(block), body.CancellationToken);
                        bool Writes(IOperation operation)
                            => operation is IInvocationOperation { Instance.Syntax: BaseExpressionSyntax } save
                                && Overridden(save.TargetMethod).Any(held => Same(held, store))
                                && Argument(save, 0) is { } writer && flow.Origins(writer) is { IsEmpty: false } origins
                                && origins.All(origin => Same(Variable(origin), method.Parameters[0]));

                        if (flow.Before(Root(block), Writes).FromEntry)
                            incomplete.Add(method);
                    }
                });
                start.RegisterSymbolEndAction(end => {
                    ImmutableArray<IMethodSymbol> constructors =
                        [.. made.InstanceConstructors.Where(held => held.Parameters is [{ Type: var type, RefKind: RefKind.None }] && AcceptsReader(type))];
                    bool bypasses = made.BaseType?.InstanceConstructors.Any(held => held.Parameters.Any(given => AcceptsReader(given.Type))) is true
                        && Reached<IMethodSymbol>(constructors, held
                            => chained.TryGetValue(Declaration(held), out IMethodSymbol? next) ? [next] : [], SymbolEqualityComparer.Default)
                            .All(held => Same(held.ContainingType, made));
                    bool broken = constructors.IsEmpty || bypasses || !incomplete.IsEmpty;
                    if (!broken && !made.IsGenericType) return;
                    Diagnostic finding = Diagnostic.Create(Descriptors.s_unstoredObject, made.Locations[0], made.Name);
                    if (broken) end.ReportDiagnostic(finding);
                    else hosts.Export(made, finding);
                });
            }),
        ];
    }
}

public sealed class MismatchedAccessRule() : RuleSource(Descriptors.s_mismatchedAccess) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        GrasshopperSdk sdk = host.Table(static held => new GrasshopperSdk(held));
        if (sdk is not { InputAdder: { } adder, DataAccess: { } data, Fits.IsEmpty: false } || sdk.InputDeclarations.IsEmpty)
            return [];

        ImmutableDictionary<object, IFieldSymbol> modes = sdk.Fits.Keys.OfType<IFieldSymbol>()
            .SelectMany(static mode => mode.ConstantValue is { } value ? new[] { (Value: value, Mode: mode) } : [])
            .ToImmutableDictionary(static row => row.Value, static row => row.Mode);
        INamedTypeSymbol? accessType = modes.Values.FirstOrDefault()?.ContainingType;
        ImmutableHashSet<ISymbol> additions = adder.GetMembers().OfType<IMethodSymbol>()
            .Where(static member => member.MethodKind is MethodKind.Ordinary && !member.IsStatic)
            .ToImmutableHashSet<ISymbol>(SymbolEqualityComparer.Default);
        ImmutableArray<ISymbol> topological = host.Members("M:Grasshopper2.Components.InputAdder.AddTopological(System.String,System.String,System.String)");
        IFieldSymbol? tree = host.Members("F:Grasshopper2.Parameters.Access.Tree").OfType<IFieldSymbol>().FirstOrDefault();
        ImmutableArray<ISymbol> settings = host.Members(
            "O:Grasshopper2.Parameters.Parameter`1.Set", "P:Grasshopper2.Parameters.Parameter`1.Presets",
            "O:Grasshopper2.Parameters.Presets`1.Add", "O:Grasshopper2.Parameters.Presets`1.AddEnum", "O:Grasshopper2.Parameters.Presets`1.AddEnumByType",
            "O:Grasshopper2.Parameters.Presets`1.Clear", "O:Grasshopper2.Parameters.Presets`1.TryCopyFrom");
        ConcurrentDictionary<INamedTypeSymbol, ImmutableList<IFieldSymbol?>> layouts = new(SymbolEqualityComparer.Default);

        ImmutableList<IFieldSymbol?> Inputs(INamedTypeSymbol owner, OperationAnalysisContext analysis) {
            if (Bases(owner).SelectMany(type => sdk.InputDeclarations.Select(declaration
                => declaration.Name).Distinct(StringComparer.Ordinal).SelectMany(name => type.GetMembers(name)))
                    .OfType<IMethodSymbol>().FirstOrDefault(method => Overridden(method).Any(held => Among(held, sdk.InputDeclarations))) is not { } method
                || method.DeclaringSyntaxReferences.FirstOrDefault()?.GetSyntax(analysis.CancellationToken) is not { } syntax
                || analysis.Compilation.GetSemanticModel(syntax.SyntaxTree).GetOperation(syntax, analysis.CancellationToken) is not IMethodBodyOperation { Parent: null } body)
                return [];

            Flow flow = host.Flow(body, ControlFlowGraph.Create(body, analysis.CancellationToken), analysis.CancellationToken);
            return Walk(body.BlockBody ?? body.ExpressionBody) ?? [];

            ImmutableList<IFieldSymbol?>? Walk(IOperation? step)
                => step switch {
                    null or IReturnOperation { ReturnedValue: null, IsImplicit: true } => [],
                    IConditionalOperation { Condition.ConstantValue: { HasValue: true, Value: bool chosen } } choice => Walk(chosen ? choice.WhenTrue : choice.WhenFalse),
                    IConditionalOperation { Condition: var test, WhenTrue: var chosen, WhenFalse: var other } when Pure(test)
                        => (Walk(chosen), Walk(other)) switch {
                            ( { } left, { } right) when left.Count == right.Count => [.. left.Zip(right, static (one, two) => Same(one, two) ? one : null)],
                            _ => null,
                        },
                    IInvocationOperation call when additions.Contains(Declaration(call.TargetMethod))
                        && call.Instance is { } receiver && flow.Origins(receiver) is { IsEmpty: false } values
                        && values.All(value => Same(Variable(value), method.Parameters[0]))
                        => Children(call)?.Add(Among(call.TargetMethod, topological) ? tree : Access(call.Arguments)),
                    IObjectCreationOperation { Constructor: { } made } creation when Shipped(made, adder) => Children(creation),
                    var configured when Among(Target(configured), settings) => Children(configured),
                    IBlockOperation or IExpressionStatementOperation or IVariableDeclarationGroupOperation or IVariableDeclarationOperation
                        or IVariableDeclaratorOperation or IVariableInitializerOperation or IArgumentOperation or IArrayCreationOperation
                        or IArrayInitializerOperation or IConversionOperation { IsImplicit: true, OperatorMethod: null }
                        or ISimpleAssignmentOperation { Target: IDiscardOperation } => Children(step),
                    IDiscardOperation => [],
                    var pure when Pure(pure) => [],
                    _ => null,
                };

            ImmutableList<IFieldSymbol?>? Children(IOperation step)
                => step.ChildOperations.Aggregate<IOperation, ImmutableList<IFieldSymbol?>?>([],
                    (before, child) => before is not null && Walk(child) is { } added ? before.AddRange(added) : null);

            IFieldSymbol? Access(ImmutableArray<IArgumentOperation> arguments)
                => arguments.FirstOrDefault(argument => Same(argument.Parameter?.Type, accessType))?.Value.ConstantValue
                    is { HasValue: true, Value: { } value } && modes.TryGetValue(value, out IFieldSymbol? access) ? access : null;
        }

        return [new Rule.Call([.. sdk.Reads.Keys], (found, analysis) => {
            if (found is not IInvocationOperation { Instance: { } receiver } call || Argument(call, 0) is not { ConstantValue: { HasValue: true, Value: int index } }
                || analysis.ContainingSymbol is not IMethodSymbol method || !Overridden(method).Any(held => Among(held, sdk.Processes))
                || method.Parameters.FirstOrDefault(parameter => Same(parameter.Type, data)) is not { } input
                || Fulfilled(call.TargetMethod).Select(Declaration).FirstOrDefault(sdk.Reads.ContainsKey) is not { } read)
                return;

            ISymbol wanted = sdk.Reads[read];
            ImmutableList<IFieldSymbol?> declared = layouts.GetOrAdd(method.ContainingType, made => Inputs(made, analysis));
            if (index >= 0 && index < declared.Count && declared[index] is { } access && !Same(access, wanted) && sdk.Fits.TryGetValue(access, out ISymbol? fitted)
                && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken).Origins(receiver) is { IsEmpty: false } origins
                && origins.All(origin => Same(Variable(origin), input)))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_mismatchedAccess, Named(call), call.TargetMethod.Name, index, access.Name, fitted.Name));
        })];
    }
}

public sealed class UnitScalingResultRule() : RuleSource(Descriptors.s_unitScalingResult) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
        => [
            new Rule.Call(host.Table(static held => new GrasshopperSdk(held)).UnitScales, (found, analysis) => {
                if (found is not IInvocationOperation call || call.Arguments.FirstOrDefault(static argument => argument.Parameter?.RefKind is RefKind.Out) is not { } output)
                    return;

                Flow flow = host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken);
                if (flow.Reads(output).Any(read =>
                    flow.Origins(read) is { IsEmpty: false } factors && factors.All(origin => origin.Syntax == output.Syntax)
                    && (Consumer(read) is IBinaryOperation { OperatorKind: BinaryOperatorKind.Multiply, OperatorMethod: null }
                        || (Consumer(read) is ICompoundAssignmentOperation { OperatorKind: BinaryOperatorKind.Multiply, OperatorMethod: null, Value: var value }
                            && Stripped(value) == read))
                    && flow.Guarded(read, (condition, truth) => Identity(condition, truth, call, flow))))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_unitScalingResult, Named(call), call.TargetMethod.Name));
            }),
        ];

    private static bool Identity(IOperation condition, bool truth, IInvocationOperation call, Flow flow)
        => Stripped(condition) switch {
            IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var operand }
                => Identity(operand, !truth, call, flow),
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, OperatorMethod: null } comparison
                when comparison.LeftOperand.ConstantValue is { HasValue: true, Value: bool left }
                => Identity(comparison.RightOperand, (comparison.OperatorKind is BinaryOperatorKind.Equals) == (left == truth), call, flow),
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, OperatorMethod: null } comparison
                when comparison.RightOperand.ConstantValue is { HasValue: true, Value: bool right }
                => Identity(comparison.LeftOperand, (comparison.OperatorKind is BinaryOperatorKind.Equals) == (right == truth), call, flow),
            var value => truth && flow.Origins(value) is { IsEmpty: false } origins && origins.All(origin => origin.Syntax == call.Syntax),
        };
}

public sealed class RejectedDeclarationRule() : RuleSource(Descriptors.s_rejectedDeclaration) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        GrasshopperSdk sdk = host.Table(static held => new GrasshopperSdk(held));
        INamedTypeSymbol? repository = host.Type("T:Grasshopper2.Types.Conversion.ConversionRepository");
        Harvest conversions = new(OperationKind.MethodReference);
        ImmutableArray<ISymbol> integerPresets = host.Members(
            "O:Grasshopper2.Components.InputAdder.AddEnum", "O:Grasshopper2.Components.ModularInputAdder.AddEnum",
            "O:Grasshopper2.Components.ModularInputAdder.AddHiddenEnum", "O:Grasshopper2.Parameters.Standard.IntegerParameter.SetEnum");
        ISymbol? noBake = host.Members("F:Grasshopper2.Bake.BakeDataState.None").SingleOrDefault();
        return [
            new Rule.Assembly(() => conversions),
            new Rule.Symbol([SymbolKind.Method], (symbol, analysis) => {
                if (symbol is not IMethodSymbol method || Marked(method, sdk.Merit) is not { } mark) return;
                if (Converted(method, mark, sdk) is { } what)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_rejectedDeclaration, method.Locations[0], method.Name, what, "never adds it as a conversion"));
                else if (method.ContainingType is { IsGenericType: true, IsAbstract: false } owner && repository is not null && Derives(owner, repository))
                    conversions.Export(method, Diagnostic.Create(Descriptors.s_rejectedDeclaration, method.Locations[0], method.Name,
                        "belongs to an open conversion repository", "cannot discover it without a closed delegate"));
            }),
            Registration(host, sdk, conversions.Register),
            .. new (ImmutableArray<ISymbol> Members, Func<IOperation, (IOperation Site, string What, string Consequence)?> Refuses)[] {
                (integerPresets, static found => found is IInvocationOperation {
                    TargetMethod.TypeArguments: [INamedTypeSymbol { EnumUnderlyingType.SpecialType: not SpecialType.System_Int32 } enumeration],
                } ? (found, $"uses `{enumeration.Name}` with a non-`int` backing type", "cannot use the value as a 32-bit integer preset") : null),
                (host.Members("O:Grasshopper2.Bake.BakeContext.FindBakedObjects"), found => found is IInvocationOperation call
                    && Argument(call, 1) is { } argument && Stripped(argument) is IBinaryOperation { OperatorKind: BinaryOperatorKind.Or, ConstantValue.Value: int mask } flags
                    && noBake is IFieldSymbol { ConstantValue: int empty } && mask != empty
                    && (Same(Target(Stripped(flags.LeftOperand)), noBake) || Same(Target(Stripped(flags.RightOperand)), noBake))
                    ? (argument, "combines `BakeDataState.None` with another state", "excludes objects without a bake key") : null),
                (sdk.Errors, found => found is IInvocationOperation call && Argument(call, 2) is { ConstantValue: { HasValue: true, Value: var message } } format
                    && Format(message) is { } error ? (format, "receives an invalid format argument", error) : null),
                ([.. sdk.Setting?.InstanceConstructors ?? []], found => found switch {
                    IObjectCreationOperation { Arguments: var arguments } when arguments
                        .FirstOrDefault(static argument => argument.Parameter?.Ordinal is 0)?.Value is { ConstantValue: { HasValue: true, Value: var name } } given
                        && string.IsNullOrWhiteSpace(name as string) => (given, "has an empty setting name", "throws `ArgumentNullException` during construction"),
                    IObjectCreationOperation { Arguments: var arguments } when arguments
                        .FirstOrDefault(static argument => argument.Parameter?.Ordinal is 1)?.Value is { } file && Null(Stripped(file))
                        => (file, "has no settings file", "throws `ArgumentNullException` during construction"),
                    IObjectCreationOperation { Type: INamedTypeSymbol { TypeArguments: [var held] } }
                        when held.TypeKind is not (TypeKind.Enum or TypeKind.TypeParameter or TypeKind.Error)
                            && !sdk.Settled.Any(settled => Same(settled, held))
                            && !Same(held, sdk.Storable) && !held.AllInterfaces.Any(face => Same(face, sdk.Storable))
                        => (found, $"holds `{held.Name}`, which `Setting<T>` cannot read", "throws `NotSupportedException` during construction"),
                    _ => null,
                }),
                (sdk.SandBox, found => found is IFieldReferenceOperation field && Overwritten(field)
                    ? (field, "is assigned in place of `+=` or `-=`", "drops every other handler") : null),
                (sdk.Adders, found => found is IInvocationOperation call
                    && call.Arguments.FirstOrDefault(argument => Same(argument.Parameter?.Type, sdk.Parameter))?.Value is { } given
                    ? Null(Stripped(given)) ? (given, "receives a null parameter", "cannot add it")
                    : Stripped(given) is { } value && Holder(value) is ILocalSymbol or IParameterSymbol or IFieldSymbol { IsStatic: true, IsReadOnly: true }
                        && call.Parent is IExpressionStatementOperation { Parent: IBlockOperation { Operations: var statements } } step
                        && statements.IndexOf(step) is > 0 and var index
                        && statements[index - 1] is IExpressionStatementOperation { Operation: IInvocationOperation previous } && Among(previous.TargetMethod, sdk.Adders)
                        && previous.Arguments.FirstOrDefault(argument => Same(argument.Parameter?.Type, sdk.Parameter))?.Value is { } prior
                        && Same(Holder(value), Holder(prior))
                        ? (given, "receives the same parameter already added by the preceding call", "throws `ArgumentException`")
                        : null
                    : null),
            }.Select(row => new Rule.Call(row.Members, (found, analysis) => {
                if (row.Refuses(found) is { } refusal)
                    Report(analysis, found, refusal.Site, refusal.What, refusal.Consequence);
            })),
            Validation(host),
            Metadata(host),
            Loading(host),
        ];
    }

    private static Rule.Call Registration(Host host, GrasshopperSdk sdk, Action<IEnumerable<IOperation>> register) {
        INamedTypeSymbol? reflection = host.Type(typeof(System.Reflection.MethodInfo));
        ImmutableArray<ISymbol> lookups = host.Members($"O:{typeof(Type).FullName}.{nameof(Type.GetMethod)}");
        ImmutableArray<ISymbol> methods = host.Members($"P:{typeof(Delegate).FullName}.{nameof(Delegate.Method)}");

        string? Refusal(IOperation origin, Flow flow)
            => origin switch {
                IInvocationOperation { Instance: { } owner } lookup when Among(lookup.TargetMethod, lookups) && flow.Origins(owner).Any(sdk.OpenType)
                    => "receives a method on an open generic type",
                IMethodReferenceOperation { Method: var method } when Marked(method, sdk.Merit) is { } mark && Converted(method.OriginalDefinition, mark, sdk) is null
                    => Converted(method, mark, sdk),
                _ => null,
            };

        return new Rule.Call(sdk.Registrations, (found, analysis) => {
            if (found is not IInvocationOperation call) return;
            if (call.Arguments is [{ Value: var value, Parameter: { } parameter }]) {
                bool conversion = Same(parameter.Type, reflection);
                if (Null(Stripped(value))) {
                    Report(analysis, call, value, "receives null", conversion ? "throws `ArgumentNullException`" : "refuses to register it");
                    return;
                }

                if (conversion) {
                    Flow flow = host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken);
                    ImmutableArray<IOperation> origins = flow.Origins(value,
                        held => held is IPropertyReferenceOperation read && Among(read.Property, methods) ? read.Instance : null);
                    register(origins);
                    if (origins.Select(origin => Refusal(origin, flow)).OfType<string>().FirstOrDefault() is { } why)
                        Report(analysis, call, value, why, "never adds it as a conversion");
                }
            }

            if (Discarded(call)) Report(analysis, call, call, "discards the registration result", "can reject registration without the caller seeing the failure");
        });
    }

    private static Rule.Call Validation(Host host) {
        INamedTypeSymbol? mode = host.Type("T:Grasshopper2.Doc.SolutionMode");
        ImmutableArray<ISymbol> starts = host.Members("O:Grasshopper2.Doc.SolutionServer.StartWait");
        ImmutableArray<ISymbol> unvalidated = host.Members("F:Grasshopper2.Doc.SolutionMode.Regular", "F:Grasshopper2.Doc.SolutionMode.Headless");
        ImmutableArray<ISymbol> reads = host.Members("M:Grasshopper2.Doc.Solution.IsParameterHashValid(Grasshopper2.Parameters.IParameter)",
            "P:Grasshopper2.Doc.Solution.InvalidParameters");
        ImmutableHashSet<object> modes = [.. unvalidated.OfType<IFieldSymbol>().Select(static field => field.ConstantValue).OfType<object>()];
        return new Rule.Call(reads, (found, analysis) => {
            IOperation? instance = found switch {
                IInvocationOperation read => read.Instance,
                IPropertyReferenceOperation read => read.Instance,
                _ => null,
            };
            if (instance is not null && host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken).Origins(instance) is { IsEmpty: false } origins
                && origins.All(origin => origin switch {
                    IInvocationOperation call when Among(call.TargetMethod, starts) => call.TargetMethod.Parameters.IsEmpty || Unvalidated(call.Arguments),
                    IObjectCreationOperation { Arguments: var arguments } => Unvalidated(arguments),
                    _ => false,
                }))
                Report(analysis, found, found, "reads a solution started without validation", "has no validation results to return");
        });

        bool Unvalidated(ImmutableArray<IArgumentOperation> arguments)
            => arguments.Any(argument => Same(argument.Parameter?.Type, mode)
                && argument.Value.ConstantValue is { HasValue: true, Value: { } value } && modes.Contains(value));
    }

    private static Rule.Call Metadata(Host host) {
        INamedTypeSymbol? name = host.Type("T:Grasshopper2.Data.Meta.MetaName");
        INamedTypeSymbol? large = host.Type(typeof(System.Numerics.BigInteger));
        ImmutableArray<ISymbol> writes = host.Members("M:Grasshopper2.Data.Meta.MetaData.Add(Grasshopper2.Data.Meta.MetaName,System.Int32)");
        ImmutableArray<ISymbol> reads = host.Members("M:Grasshopper2.Data.Meta.MetaData.Get``1(Grasshopper2.Data.Meta.MetaName,``0@)",
            "M:Grasshopper2.Data.Meta.MetaDataExtensions.TryGet``1(Grasshopper2.Data.Meta.MetaData,Grasshopper2.Data.Meta.MetaName,``0@)");
        return new Rule.Call(reads, (found, analysis) => {
            if (found is IInvocationOperation { TargetMethod.TypeArguments: [var type] } call && Same(type, large) && Receiver(call) is { } metadata
                && call.Arguments.FirstOrDefault(argument => Same(argument.Parameter?.Type, name)) is { Value: var key }
                && host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                && flow.Origins(metadata) is [IInvocationOperation added] && Among(added.TargetMethod, writes)
                && Argument(added, 0) is { } original && Documents.SameIdentity(Documents.Identity(flow, original), Documents.Identity(flow, key)))
                Report(analysis, found, found, "requests `BigInteger` from an `int` entry", "throws while unboxing instead of widening the integer");
        });
    }

    private static Rule.Call Loading(Host host) {
        ImmutableArray<ISymbol> loads = host.Members(
            "M:Grasshopper2.Doc.DocumentIO.Open(System.String,System.Collections.Generic.IEnumerable{Grasshopper2.Doc.Document},System.Action{Grasshopper2.Doc.Document})");
        ImmutableArray<ISymbol> unattended = host.Members("P:Rhino.RhinoApp.IsRunningHeadless", "P:Rhino.RhinoApp.IsRunningUnattended");
        IParameterSymbol? resolves = host.Members("M:Grasshopper2.Doc.DocumentIO.#ctor(Grasshopper2.Doc.Document,System.Boolean,System.Boolean,System.Boolean,System.Boolean)")
            .OfType<IMethodSymbol>().SelectMany(static member => member.Parameters).SingleOrDefault(static parameter => parameter.Name is "resolvePlugins");
        return new Rule.Call(loads, (found, analysis) => {
            if (found is IInvocationOperation { Instance: { } source }
                && host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                && flow.Origins(source) is [IObjectCreationOperation { Arguments: var arguments }]
                && arguments.Any(argument => Same(argument.Parameter, resolves) && argument.Value.ConstantValue is { HasValue: true, Value: true })
                && flow.Guarded(found, (condition, outcome) => outcome && Among(Target(Stripped(condition)), unattended)))
                Report(analysis, found, found, "opens a file with plug-in resolution enabled on a headless path", "can open a missing plug-in dialog");
        });
    }

    private static void Report(OperationAnalysisContext analysis, IOperation found, IOperation site, string what, string consequence)
        => analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_rejectedDeclaration, site.Syntax.GetLocation(),
            Target(found) is { } member ? Label(member) : found.Syntax.ToString(), what, consequence));

    private static string? Converted(IMethodSymbol method, AttributeData mark, GrasshopperSdk sdk)
        => method switch {
            { ReturnsVoid: false } => "returns a value",
            { IsGenericMethod: true } => "is a generic method",
            { IsStatic: false } => "requires an instance to bind its open delegate",
            { Parameters: not [{ RefKind: RefKind.None }, { RefKind: RefKind.Out }] } => "takes other than one input and one `out` result",
            { Parameters: [var input, var output] } when SymbolEqualityComparer.Default.Equals(input.Type, output.Type) => "converts a type to itself",
            { Parameters: [var input, var output] } when input.Type.IsRefLikeType || output.Type.IsRefLikeType
                || input.Type.TypeKind is TypeKind.Pointer or TypeKind.FunctionPointer || output.Type.TypeKind is TypeKind.Pointer or TypeKind.FunctionPointer
                => "takes a type the conversion delegate cannot use as a generic argument",
            _ when mark.ConstructorArguments is [{ Value: var merit }] && sdk.Zilch.Any(zilch => Equals(zilch.ConstantValue, merit)) => "has merit `Zilch`",
            _ => null,
        };

    private static string? Format(object? message) {
        if (message is not string format) return "throws `ArgumentNullException`";
        try {
            _ = string.Format(System.Globalization.CultureInfo.InvariantCulture, format, "", "");
            return null;
        } catch (FormatException) {
            return "throws `FormatException`";
        }
    }
}

public sealed class SolveRule() : RuleSource(Descriptors.s_solveWrite, Descriptors.s_uncancelledSolve) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
        => host.Table(static held => new GrasshopperSdk(held)) is { Processes.IsEmpty: false } grasshopper
            ? [new Rule.Assembly(() => new Solves(
                host, host.Table(static held => new CallGraph(held)), grasshopper, host.Table(static held => new RhinoSdk(held))))]
            : [];

    private sealed record Solves(Host Host, CallGraph Graph, GrasshopperSdk Grasshopper, RhinoSdk Rhino) : Ledger {
        private readonly ImmutableArray<ISymbol> _polls = Host.Members(
            $"M:{typeof(CancellationToken).FullName}.{nameof(CancellationToken.ThrowIfCancellationRequested)}",
            $"P:{typeof(CancellationToken).FullName}.{nameof(CancellationToken.IsCancellationRequested)}");
        private readonly INamedTypeSymbol? _token = Host.Type(typeof(CancellationToken));
        private readonly ConcurrentBag<(ISymbol From, ISymbol? Into, SyntaxReference Site)> _uses = [];
        private readonly ConcurrentBag<(ISymbol Body, SyntaxReference Loop)> _loops = [];

        internal override ImmutableArray<OperationKind> Kinds { get; } = [.. CallGraph.s_kinds, OperationKind.Loop];

        internal override void See(IOperation found, OperationAnalysisContext analysis) {
            Graph.See(found, analysis);
            if (Grasshopper.Tokens.IsEmpty) return;
            if (found is ILoopOperation loop && !Bounded(loop)) _loops.Add((CallGraph.Caller(loop, analysis), loop.Syntax.GetReference()));
            IEnumerable<(IOperation Value, ISymbol? Into)> reads = found switch {
                IInvocationOperation { Instance: { } receiver } poll when Among(poll.TargetMethod, _polls) => [(receiver, null)],
                IPropertyReferenceOperation { Instance: { } receiver } poll when Among(poll.Property, _polls)
                    && Consumer(poll) is not ISimpleAssignmentOperation { Target: IDiscardOperation } => [(receiver, null)],
                IInvocationOperation call when !Same(call.TargetMethod.ContainingType, _token)
                    => from argument in call.Arguments
                       where !argument.IsImplicit && Same(argument.Parameter?.Type, _token)
                       select (argument.Value, Sourced(call.TargetMethod) ? Declaration(argument.Parameter!) : null),
                _ => [],
            };
            foreach ((IOperation value, ISymbol? into) in reads)
                foreach (IOperation origin in Host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken).Origins(value))
                    if ((Variable(origin) ?? Target(origin)) is { } source && (source is IParameterSymbol || Among(source, Grasshopper.Tokens)))
                        _uses.Add((Declaration(source), into, found.Syntax.GetReference()));
        }

        internal override void Close(CompilationAnalysisContext end) {
            ImmutableArray<ISymbol> solves = [.. Graph.Implementations(Grasshopper.Processes).Select(static row => (ISymbol)row.Method).Distinct(SymbolEqualityComparer.Default)];
            ILookup<ISymbol, SyntaxReference> loops = _loops.ToLookup(static row => row.Body, static row => row.Loop, SymbolEqualityComparer.Default);
            Func<ISymbol, bool> everywhere = static _ => false;
            bool Modifies(ISymbol member) => Among(member, Rhino.ObjectEdits) || Among(member, Rhino.Scripts);
            ILookup<ISymbol, ISymbol> supplied = _uses.Where(static use => use.Into is not null)
                .ToLookup(static use => use.Into!, static use => use.From, SymbolEqualityComparer.Default);
            ImmutableHashSet<ISymbol> checkedTokens = Reached(_uses.Where(static use => use.Into is null).Select(static use => use.From),
                parameter => supplied[parameter], SymbolEqualityComparer.Default).ToImmutableHashSet(SymbolEqualityComparer.Default);
            ImmutableHashSet<(SyntaxTree, TextSpan)> observations = [
                .. from use in _uses
                   where Among(use.From, Grasshopper.Tokens) && (use.Into is null || checkedTokens.Contains(use.Into))
                   select (use.Site.SyntaxTree, use.Site.Span),
            ];
            bool Observed(SyntaxReference site) => observations.Contains((site.SyntaxTree, site.Span));
            ILookup<ISymbol, SyntaxReference> uncancelled = (
                from body in loops
                let edges = Graph.Reached([body.Key], static _ => true, everywhere).ToLookup(static row => row.Site.SyntaxTree)
                from loop in body
                let inside = edges[loop.SyntaxTree].Where(row => loop.Span.Contains(row.Site.Span))
                where !inside.Any(row => Observed(row.Site))
                    && !Graph.Reached(inside.SelectMany(static row => row.Bodies), static _ => true, everywhere).Any(row => Observed(row.Site))
                select (Body: body.Key, Loop: loop)).ToLookup(static row => row.Body, static row => row.Loop, SymbolEqualityComparer.Default);

            foreach (Diagnostic finding in
                (from row in Graph.Reached(solves, Modifies, everywhere)
                 select Diagnostic.Create(Descriptors.s_solveWrite,
                     Location.Create(row.Site.SyntaxTree, row.Site.Span), row.Site.GetSyntax(end.CancellationToken), Label(row.Root)))
                .Concat(
                    from solve in solves
                    where uncancelled.Count > 0
                    from body in Graph.Reached([solve], static _ => true, everywhere).SelectMany(static row => row.Bodies)
                        .Prepend(CallGraph.Node(solve)).Distinct(SymbolEqualityComparer.Default)
                    from loop in uncancelled[body]
                    select Diagnostic.Create(Descriptors.s_uncancelledSolve, Location.Create(loop.SyntaxTree, loop.Span), Label(solve))))
                end.ReportDiagnostic(finding);
        }

        private static bool Bounded(ILoopOperation loop)
            => loop switch {
                IForEachLoopOperation { Collection: var items } => Stripped(items) switch {
                    IArrayCreationOperation { DimensionSizes: var sizes } => sizes.All(static size => size.ConstantValue.HasValue),
                    ICollectionExpressionOperation { Elements: var elements } => elements.All(static element => element is not ISpreadOperation),
                    _ => false,
                },
                IForLoopOperation {
                    Before: [IVariableDeclarationGroupOperation { Declarations: [IVariableDeclarationOperation { Declarators: [var counter] }] }],
                    Condition: IBinaryOperation {
                        OperatorMethod: null, LeftOperand: ILocalReferenceOperation left,
                        RightOperand.ConstantValue: { HasValue: true, Value: int limit }
                    } test,
                    AtLoopBottom: [IExpressionStatementOperation { Operation: IIncrementOrDecrementOperation { OperatorMethod: null, Target: var stepped } update }],
                } iteration when counter.Symbol.Type.SpecialType is SpecialType.System_Int32 && counter.Initializer?.Value.ConstantValue.HasValue is true
                    && Same(left.Local, counter.Symbol) && Same(Variable(stepped), counter.Symbol)
                    && !iteration.Body.DescendantsAndSelf().SelectMany(Assigned).Any(assigned => Same(assigned, counter.Symbol))
                    => (test.OperatorKind, update.Kind) switch {
                        (BinaryOperatorKind.LessThan, OperationKind.Increment) or (BinaryOperatorKind.GreaterThan, OperationKind.Decrement) => true,
                        (BinaryOperatorKind.LessThanOrEqual, OperationKind.Increment) => limit < int.MaxValue,
                        (BinaryOperatorKind.GreaterThanOrEqual, OperationKind.Decrement) => limit > int.MinValue,
                        _ => false,
                    },
                _ => false,
            };
    }
}
