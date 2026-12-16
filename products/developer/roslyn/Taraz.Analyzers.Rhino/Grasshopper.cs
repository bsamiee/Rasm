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
        ImmutableHashSet<ISymbol> reachable = Graph.Reached(solves.Select(static row => row.Method), static _ => true, static _ => false)
            .SelectMany(static row => row.Bodies).ToImmutableHashSet(SymbolEqualityComparer.Default);
        ImmutableArray<ISymbol> roots = [
            .. solves.Where(row => !Interfaced(row.Type, end)).Select(static row => row.Method),
            .. Graph.Given(taker => Among(taker, Grasshopper.AnimationProgress)),
            .. Graph.Given(taker => Among(taker, Rhino.Backgrounds)).Where(body => reachable.Contains(CallGraph.Node(body))),
        ];
        foreach (Diagnostic finding in (
            from site in Graph.Reached(roots, held => Reading(held) is not null, Dispatched).Select(static row => row.Site)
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
            .Select(hook => Bases(type).SelectMany(owner => owner.GetMembers(hook.Name)).OfType<IMethodSymbol>().FirstOrDefault(method => Overridden(method).Any(held => Same(held, hook))))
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

    private static bool Own(IOperation held)
        => held is not (IAnonymousFunctionOperation or ILocalFunctionOperation)
        && Ancestor<IOperation>(held, static outer => outer is IAnonymousFunctionOperation or ILocalFunctionOperation) is null;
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
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_droppedTreeEdit, Named(call), call.TargetMethod.Name, call.TargetMethod.ReturnType.ToDisplayString(s_shown)));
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
                    static (site, _, end) => end.Compilation.GetSemanticModel(site.SyntaxTree).GetOperation(site.GetSyntax(end.CancellationToken), end.CancellationToken) is IInvocationOperation call
                        ? Diagnostic.Create(Descriptors.s_unbudgetedParallel, Named(call), Label(call.TargetMethod)) : null);
            })]
            : [];
}

public sealed class UnstoredObjectRule() : RuleSource(Descriptors.s_unstoredObject) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
        => host.Table(static held => new GrasshopperSdk(held)) is { DocumentObject: { } stored, Reader: { } reader, Stores: [IMethodSymbol store, ..] }
            ? [new Rule.Type(start => {
                if (start.Symbol is not INamedTypeSymbol { TypeKind: TypeKind.Class, IsAbstract: false } made || !made.AllInterfaces.Any(face => Same(face, stored)))
                    return;

                bool Reads(ITypeSymbol type)
                    => ((CSharpCompilation)host.Compilation).ClassifyConversion(reader, type) is { IsIdentity: true } or { IsImplicit: true, IsReference: true };

                ConcurrentDictionary<ISymbol, IMethodSymbol> chained = new(SymbolEqualityComparer.Default);
                ConcurrentBag<IMethodSymbol> incomplete = [];
                start.RegisterOperationBlockAction(body => {
                    if (body.OwningSymbol is not IMethodSymbol method || !Same(method.ContainingType, made)
                        || body.OperationBlocks.FirstOrDefault() is not { } block)
                        return;

                    if (method.MethodKind is MethodKind.Constructor && method.Parameters.Any(parameter => Reads(parameter.Type))
                        && Root(block) is IConstructorBodyOperation { Initializer: { } initializer }
                        && initializer.DescendantsAndSelf().OfType<IInvocationOperation>().FirstOrDefault(static call => call.TargetMethod.MethodKind is MethodKind.Constructor) is { } call
                        && call.Arguments.Any(argument => argument.Parameter is { Type: var type } && Reads(type)
                            && Chain(argument.Value, static value => value is IConversionOperation { OperatorMethod: null, Conversion.IsReference: true, Operand: var operand } ? operand : null)
                                .Last() is IParameterReferenceOperation { Parameter: var supplied }
                            && Reads(supplied.Type) && Same(supplied.ContainingSymbol, method)))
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
                    ImmutableArray<IMethodSymbol> constructors = [.. made.InstanceConstructors.Where(held => held.Parameters is [{ Type: var type, RefKind: RefKind.None }] && Reads(type))];
                    bool bypasses = made.BaseType?.InstanceConstructors.Any(held => held.Parameters.Any(given => Reads(given.Type))) is true
                        && Reached<IMethodSymbol>(constructors, held => chained.TryGetValue(Declaration(held), out IMethodSymbol? next) ? [next] : [], SymbolEqualityComparer.Default)
                            .All(held => Same(held.ContainingType, made));
                    if (constructors.IsEmpty || bypasses || made.IsGenericType || !incomplete.IsEmpty)
                        end.ReportDiagnostic(Diagnostic.Create(Descriptors.s_unstoredObject, made.Locations[0], made.Name));
                });
            })]
            : [];
}

public sealed class MismatchedAccessRule() : RuleSource(Descriptors.s_mismatchedAccess) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        GrasshopperSdk sdk = host.Table(static held => new GrasshopperSdk(held));
        if (sdk is not { InputAdder: { } adder, DataAccess: { } data, Fits.IsEmpty: false } || sdk.InputDeclarations.IsEmpty)
            return [];

        ImmutableDictionary<object, IFieldSymbol> modes = sdk.Fits.Keys.OfType<IFieldSymbol>()
            .Where(static field => field.ConstantValue is not null).ToImmutableDictionary(static field => field.ConstantValue!);
        INamedTypeSymbol? accessType = modes.Values.FirstOrDefault()?.ContainingType;
        ImmutableHashSet<ISymbol> additions = adder.GetMembers().OfType<IMethodSymbol>()
            .Where(static member => member.MethodKind is MethodKind.Ordinary && !member.IsStatic)
            .ToImmutableHashSet<ISymbol>(SymbolEqualityComparer.Default);
        ImmutableArray<ISymbol> topological = host.Members("M:Grasshopper2.Components.InputAdder.AddTopological(System.String,System.String,System.String)");
        IFieldSymbol? tree = host.Members("F:Grasshopper2.Parameters.Access.Tree").OfType<IFieldSymbol>().FirstOrDefault();
        ConcurrentDictionary<INamedTypeSymbol, ImmutableList<IFieldSymbol?>> layouts = new(SymbolEqualityComparer.Default);

        ImmutableList<IFieldSymbol?> Inputs(INamedTypeSymbol owner, OperationAnalysisContext analysis) {
            if (Bases(owner).SelectMany(type => sdk.InputDeclarations.Select(declaration => declaration.Name).Distinct(StringComparer.Ordinal).SelectMany(name => type.GetMembers(name)))
                    .OfType<IMethodSymbol>().FirstOrDefault(method => Overridden(method).Any(held => Among(held, sdk.InputDeclarations))) is not { } method
                || method.DeclaringSyntaxReferences.FirstOrDefault()?.GetSyntax(analysis.CancellationToken) is not { } syntax
                || analysis.Compilation.GetSemanticModel(syntax.SyntaxTree).GetOperation(syntax, analysis.CancellationToken) is not IMethodBodyOperation { Parent: null } body)
                return [];

            Flow flow = host.Flow(body, ControlFlowGraph.Create(body, analysis.CancellationToken), analysis.CancellationToken);
            (ImmutableList<IFieldSymbol?> items, bool complete) = Walk(body.BlockBody ?? body.ExpressionBody);
            return complete ? items : [];

            (ImmutableList<IFieldSymbol?> Items, bool Complete) Walk(IOperation? step)
                => step switch {
                    null or IReturnOperation { ReturnedValue: null, IsImplicit: true } => ([], true),
                    IVariableDeclarationGroupOperation declarations when declarations.Declarations.All(declaration => declaration.Declarators.All(
                        static local => local.Initializer is null || Pure(local.Initializer.Value))) => ([], true),
                    IBlockOperation { Operations: var statements } => statements.Aggregate((Items: ImmutableList<IFieldSymbol?>.Empty, Complete: true),
                        (before, statement) => before.Complete && Walk(statement) is (var added, true) ? (before.Items.AddRange(added), true) : ([], false)),
                    IConditionalOperation { Condition.ConstantValue: { HasValue: true, Value: bool chosen } } choice => Walk(chosen ? choice.WhenTrue : choice.WhenFalse),
                    IConditionalOperation { Condition: var test, WhenTrue: var chosen, WhenFalse: var other } when Pure(test)
                        => (Walk(chosen), Walk(other)) switch {
                            ((var left, true), (var right, true)) when left.Count == right.Count
                                => ([.. left.Zip(right, static (one, two) => Same(one, two) ? one : null)], true),
                            _ => ([], false),
                        },
                    IExpressionStatementOperation { Operation: IInvocationOperation call } when additions.Contains(Declaration(call.TargetMethod))
                        && call.Instance is { } receiver && flow.Origins(receiver) is { IsEmpty: false } values
                        && values.All(value => Same(Variable(value), method.Parameters[0]))
                        && call.Arguments.All(argument => Pure(argument.Value) || (Stripped(argument.Value) is IObjectCreationOperation { Constructor: { } made }
                            && Shipped(made, adder)))
                        => ([Among(call.TargetMethod, topological) ? tree : call.Arguments.FirstOrDefault(argument => Same(argument.Parameter?.Type, accessType))?.Value.ConstantValue
                            is { HasValue: true, Value: { } value } && modes.TryGetValue(value, out IFieldSymbol? found) ? found : null], true),
                    _ => ([], false),
                };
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
                        || (Consumer(read) is ICompoundAssignmentOperation { OperatorKind: BinaryOperatorKind.Multiply, OperatorMethod: null, Value: var value } && Stripped(value) == read))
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
        INamedTypeSymbol? reflection = host.Type(typeof(System.Reflection.MethodInfo));
        return [
            new Rule.Symbol([SymbolKind.Method], (symbol, analysis) => {
                if (symbol is IMethodSymbol method && Marked(method, sdk.Merit) is { } mark && Converted(method, mark, sdk) is { } what)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_rejectedDeclaration, method.Locations[0], method.Name, what, "never adds it as a conversion"));
            }),
            .. new (ImmutableArray<ISymbol> Members, Func<IOperation, (IOperation Site, string What, string Consequence)?> Refuses)[] {
                (sdk.Registrations, found => found is IInvocationOperation { Arguments: [{ Value: var value, Parameter: var parameter }] } && Null(Stripped(value))
                    ? (value, "receives null", Same(parameter?.Type, reflection) ? "throws `ArgumentNullException`" : "refuses to register it") : null),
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
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.s_rejectedDeclaration, refusal.Site.Syntax.GetLocation(), Target(found) is { } member ? Label(member) : found.Syntax.ToString(),
                        refusal.What, refusal.Consequence));
            })),
        ];
    }

    private static string? Converted(IMethodSymbol method, AttributeData mark, GrasshopperSdk sdk)
        => method switch {
            { ReturnsVoid: false } => "returns a value",
            { IsGenericMethod: true } or { ContainingType.IsGenericType: true } => "has unbound generic parameters",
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
                 select Diagnostic.Create(Descriptors.s_solveWrite, Location.Create(row.Site.SyntaxTree, row.Site.Span), row.Site.GetSyntax(end.CancellationToken), Label(row.Root)))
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
                    Condition: IBinaryOperation { OperatorMethod: null, LeftOperand: ILocalReferenceOperation left, RightOperand.ConstantValue: { HasValue: true, Value: int limit } } test,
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
