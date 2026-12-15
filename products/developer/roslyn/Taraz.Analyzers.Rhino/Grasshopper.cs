using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino;

// --- [SERVICES] ------------------------------------------------------------------------

file sealed record SolverReads(Host Host, GrasshopperSdk Grasshopper, RhinoSdk Rhino, IPropertySymbol Threading, IFieldSymbol Interface) : Ledger {
    private readonly ConcurrentDictionary<ISymbol, ImmutableArray<bool?>> _modes = new(SymbolEqualityComparer.Default);

    internal override ImmutableArray<OperationKind> Kinds { get; } = [.. CallGraph.s_kinds, OperationKind.SimpleAssignment];

    private CallGraph Graph => Host.Table(static held => new CallGraph(held));

    internal override void See(IOperation found, OperationAnalysisContext analysis) {
        if (CallGraph.s_kinds.Contains(found.Kind)) Graph.See(found, analysis);
        if (Sets(found) && analysis.ContainingSymbol is IMethodSymbol method) _modes.GetOrAdd(Declaration(method), _ => Modes(found, analysis));
    }

    internal override void Close(CompilationAnalysisContext end) {
        ImmutableArray<(INamedTypeSymbol Type, IMethodSymbol Method)> solves = [.. Graph.Implementations(Grasshopper.Processes)];
        ImmutableArray<ISymbol> roots = [
            .. solves.Where(row => !Interfaced(row.Type, end)).Select(static row => row.Method),
            .. Graph.Given(taker => Among(taker, Grasshopper.AnimationProgress)),
            .. Graph.Given(taker => Among(taker, Rhino.Backgrounds)).Where(body => Graph.Reached(solves.Select(static row => row.Method), held => Same(held, body), static _ => false).Any()),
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
        => held is ISimpleAssignmentOperation {
            Target: IPropertyReferenceOperation { Property: var property, Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } },
        }
        && Same(property, Threading) && Own(held);

    private ImmutableArray<bool?> Modes(IOperation found, OperationAnalysisContext analysis) {
        Flow flow = Host.Flow(found, analysis.GetControlFlowGraph());
        ImmutableArray<IOperation> own = [.. Root(found).Descendants().Where(Own)];
        IOperation first = own.Where(static held => held.ChildOperations.Count is 0).OrderBy(static held => held.Syntax.SpanStart).First();
        return [
            .. own.Where(Sets).OfType<ISimpleAssignmentOperation>().Where(set => flow.Escapes(set, Sets)).Select(set => (bool?)Chosen(flow, set))
                .Concat(flow.Escapes(first, Sets) ? [null] : []).Distinct(),
        ];
    }

    private bool Chosen(Flow flow, ISimpleAssignmentOperation set)
        => flow.Origins(set.Value) is { IsEmpty: false } origins
        && origins.All(origin => origin.ConstantValue is { HasValue: true, Value: var value } && Equals(value, Interface.ConstantValue));

    private ImmutableArray<bool?> Moded(IMethodSymbol method) => _modes.TryGetValue(Declaration(method), out ImmutableArray<bool?> held) ? held : [null];

    private bool Interfaced(INamedTypeSymbol type, CompilationAnalysisContext end)
        => Grasshopper.Hooks
            .Select(hook => Bases(type).SelectMany(owner => owner.GetMembers(hook.Name)).OfType<IMethodSymbol>().FirstOrDefault(method => Overridden(method).Any(held => Same(held, hook))))
            .OfType<IMethodSymbol>()
            .Aggregate(
                type.InstanceConstructors.All(made => Constructed(made, end, [with(SymbolEqualityComparer.Default)])),
                (mode, hook) => Moded(hook).All(written => written ?? mode));

    private bool Constructed(IMethodSymbol made, CompilationAnalysisContext end, ImmutableHashSet<ISymbol> seen)
        => !seen.Contains(Declaration(made))
        && Moded(made).All(mode => mode ?? (Chained(made, end) is { } next && Constructed(next, end, seen.Add(Declaration(made)))));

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
            _ when Dispatched(member) => null,
            { ContainingType: var owner } when Rhino.Document is { } document && Derives(owner, document) => "the Rhino document",
            _ when Rhino.EtoMember(member) => "an Eto control",
            { ContainingType: var owner } when Rhino.InterfaceType(owner) => "a Rhino UI member",
            { ContainingType: var owner } when Same(owner, Rhino.App) && Shown(Typed(member)) => "a `RhinoApp` UI member",
            _ => null,
        };

    private bool Shown(ITypeSymbol? type) => Rhino.InterfaceType(type) || (Rhino.Widget is { } widget && Derives(type, widget));

    private bool Dispatched(ISymbol held) => Among(held, Rhino.Dispatchers);

    private static ITypeSymbol? Typed(ISymbol member)
        => member switch {
            IMethodSymbol method => method.ReturnType,
            IPropertySymbol property => property.Type,
            IFieldSymbol field => field.Type,
            _ => null,
        };

    private static bool Own(IOperation held)
        => held is not (IAnonymousFunctionOperation or ILocalFunctionOperation)
        && Ancestor<IOperation>(held, static outer => outer is IAnonymousFunctionOperation or ILocalFunctionOperation) is null;
}

file sealed record UiSolves(Host Host, GrasshopperSdk Grasshopper, RhinoSdk Rhino) : Ledger {
    internal override ImmutableArray<OperationKind> Kinds => CallGraph.s_kinds;

    private CallGraph Graph => Host.Table(static held => new CallGraph(held));

    internal override void See(IOperation found, OperationAnalysisContext analysis) => Graph.See(found, analysis);

    internal override void Close(CompilationAnalysisContext end) {
        foreach (Diagnostic finding in
            from row in Graph.Reached(
                [.. Graph.Implementations(Rhino.RunCommand).Select(static row => row.Method), .. Graph.Given(Handles), .. Graph.Given(Dispatches)],
                held => Among(held, Grasshopper.Waits),
                held => Among(held, Rhino.Backgrounds))
            group row by (row.Site.SyntaxTree, row.Site.Span) into site
            select Diagnostic.Create(
                Descriptors.s_uiThreadSolve, Location.Create(site.Key.SyntaxTree, site.Key.Span), Label(Grasshopper.Waits[0]), Label(Enclosing(site.First().Root))))
            end.ReportDiagnostic(finding);
    }

    private bool Handles(ISymbol taker) => taker is IEventSymbol && Rhino.EtoMember(taker);

    private bool Dispatches(ISymbol taker) => Among(taker, Rhino.Dispatchers);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class UiThreadReadRule() : RuleSource(Descriptors.s_uiThreadRead) {
    internal override IEnumerable<Rule> Rules(Host host)
        => host.Table(static held => new GrasshopperSdk(held)) is { Processes.IsEmpty: false, Threading: [IPropertySymbol threading, ..], InterfaceThread: { } single } grasshopper
            ? [new Rule.Assembly(() => new SolverReads(host, grasshopper, host.Table(static held => new RhinoSdk(held)), threading, single))]
            : [];
}

public sealed class UiThreadSolveRule() : RuleSource(Descriptors.s_uiThreadSolve) {
    internal override IEnumerable<Rule> Rules(Host host)
        => host.Table(static held => new GrasshopperSdk(held)) is { Waits.IsEmpty: false } grasshopper
            ? [new Rule.Assembly(() => new UiSolves(host, grasshopper, host.Table(static held => new RhinoSdk(held))))]
            : [];
}

public sealed class DroppedTreeEditRule() : RuleSource(Descriptors.s_droppedTreeEdit) {
    internal override IEnumerable<Rule> Rules(Host host)
        => [
            new Rule.Call(host.Table(static held => new GrasshopperSdk(held)).TreeEdits, static (found, analysis) => {
                if (found is IInvocationOperation call && Discarded(call))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_droppedTreeEdit, Named(call), call.TargetMethod.Name, call.TargetMethod.ReturnType.ToDisplayString(s_shown)));
            }),
        ];
}

public sealed class MutatedInputRule() : RuleSource(Descriptors.s_mutatedInput) {
    internal override IEnumerable<Rule> Rules(Host host)
        => host.Table(static held => new GrasshopperSdk(held)) is { Component: { } component, Reads.IsEmpty: false } grasshopper
            ? [
                new Rule.Call(host.Table(static held => new RhinoSdk(held)).GeometryEdits, (found, analysis) => {
                    if (found is IInvocationOperation { Instance: { } receiver } call
                        && host.Flow(call, analysis.GetControlFlowGraph()).Origins(receiver, held => Inward(held, component))
                            .Select(static origin => origin is IArgumentOperation { Parameter.RefKind: RefKind.Out, Parent: IInvocationOperation given } ? given.TargetMethod : null)
                            .FirstOrDefault(given => given is not null && grasshopper.Reads.ContainsKey(Declaration(given))) is { } read)
                        analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_mutatedInput, Named(call), call.TargetMethod.Name, read.Name));
                }),
            ]
            : [];

    private static IOperation? Inward(IOperation held, INamedTypeSymbol component)
        => held switch {
            IVariableDeclaratorOperation { Parent: IForEachLoopOperation { Collection: var items } } => items,
            IArrayElementReferenceOperation { ArrayReference: var items } => items,
            IPropertyReferenceOperation { Instance: { Type: { } owner } items } when Shipped(owner.OriginalDefinition, component) => items,
            IInvocationOperation { Instance: { Type: { } owner } items } when Shipped(owner.OriginalDefinition, component) => items,
            _ => null,
        };
}

public sealed class UnbudgetedParallelRule() : RuleSource(Descriptors.s_unbudgetedParallel) {
    internal override IEnumerable<Rule> Rules(Host host)
        => host.Table(static held => new GrasshopperSdk(held)) is { Processes.IsEmpty: false } grasshopper
            ? [
                new Rule.Call(grasshopper.Parallels, (found, analysis) => {
                    if (found is IInvocationOperation call && analysis.ContainingSymbol is IMethodSymbol method && Fulfills(method, held => Among(held, grasshopper.Processes)))
                        analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_unbudgetedParallel, Named(call), Label(call.TargetMethod)));
                }),
            ]
            : [];
}

public sealed class UnstoredObjectRule() : RuleSource(Descriptors.s_unstoredObject) {
    internal override IEnumerable<Rule> Rules(Host host)
        => host.Table(static held => new GrasshopperSdk(held)) is { DocumentObject: { } stored, Reader: { } reader, Stores: [IMethodSymbol store, ..] }
            ? [new Rule.Type(start => Open(start, stored, reader, store))]
            : [];

    private static void Open(SymbolStartAnalysisContext start, INamedTypeSymbol stored, INamedTypeSymbol reader, IMethodSymbol store) {
        if (start.Symbol is INamedTypeSymbol { TypeKind: TypeKind.Class, IsAbstract: false } made && made.AllInterfaces.Any(face => Same(face, stored))) {
            ConcurrentBag<ISymbol> kept = [];
            start.RegisterOperationAction(analysis => Keep(analysis, kept, reader, store), OperationKind.Invocation);
            start.RegisterSymbolEndAction(end => Close(end, made, kept, reader, store));
        }
    }

    private static void Keep(OperationAnalysisContext analysis, ConcurrentBag<ISymbol> kept, INamedTypeSymbol reader, IMethodSymbol store) {
        if (analysis.Operation is IInvocationOperation { TargetMethod: var target, Instance: var receiver, Arguments: var arguments }
            && (target.MethodKind is MethodKind.Constructor
                ? arguments.Any(argument => Same(argument.Parameter?.Type, reader) && Variable(Stripped(argument.Value)) is IParameterSymbol)
                : receiver is { Syntax: BaseExpressionSyntax } && Overridden(target).Any(held => Same(held, store))))
            kept.Add(Declaration(analysis.ContainingSymbol));
    }

    private static void Close(SymbolAnalysisContext end, INamedTypeSymbol made, ConcurrentBag<ISymbol> kept, INamedTypeSymbol reader, IMethodSymbol store) {
        ImmutableArray<IMethodSymbol> readers = [.. made.InstanceConstructors.Where(held => held.Parameters is [{ Type: var type }] && Same(type, reader))];
        bool Missed(ISymbol member) => !kept.Contains(Declaration(member), SymbolEqualityComparer.Default);
        if (readers.IsEmpty
            || (made.BaseType?.InstanceConstructors.Any(held => held.Parameters.Any(given => Same(given.Type, reader))) is true && readers.Any(Missed))
            || made.GetMembers(store.Name).OfType<IMethodSymbol>().Any(held => held.IsOverride && Overridden(held).Any(over => Same(over, store)) && Missed(held)))
            end.ReportDiagnostic(Diagnostic.Create(Descriptors.s_unstoredObject, made.Locations[0], made.Name));
    }
}

public sealed class MismatchedAccessRule() : RuleSource(Descriptors.s_mismatchedAccess) {
    internal override IEnumerable<Rule> Rules(Host host) {
        ConcurrentDictionary<INamedTypeSymbol, ImmutableArray<IFieldSymbol?>> declared = new(SymbolEqualityComparer.Default);
        return (host.Table(static held => new GrasshopperSdk(held)), host.Table(static held => new Fitting(held)).Reads) is
            ( { Component: { } component, InputAdder: { } adder, InputDeclarations.IsEmpty: false } grasshopper, { IsEmpty: false } fitting)
            ? [
                new Rule.Call([.. grasshopper.Reads.Keys], (found, analysis) => {
                    if (found is IInvocationOperation call && Argument(call, ordinal: 0) is { ConstantValue: { HasValue: true, Value: int index } }
                        && analysis.ContainingSymbol.ContainingType is { } owner && Derives(owner, component)
                        && declared.GetOrAdd(owner, made => Inputs(made, grasshopper, adder, [.. fitting.Keys.OfType<IFieldSymbol>()], analysis)) is var inputs
                        && index >= 0 && index < inputs.Length && inputs[index] is { } access
                        && grasshopper.Reads.TryGetValue(Declaration(call.TargetMethod), out ISymbol? wanted) && !Same(access, wanted)
                        && fitting.TryGetValue(access, out ISymbol? fitted))
                        analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_mismatchedAccess, Named(call), call.TargetMethod.Name, index, access.Name, fitted.Name));
                }),
            ]
            : [];
    }

    private static ImmutableArray<IFieldSymbol?> Inputs(
        INamedTypeSymbol owner, GrasshopperSdk grasshopper, INamedTypeSymbol adder, ImmutableArray<IFieldSymbol> accesses, OperationAnalysisContext analysis)
        => Bases(owner).SelectMany(held => grasshopper.InputDeclarations.SelectMany(declaration => held.GetMembers(declaration.Name))).OfType<IMethodSymbol>()
                .FirstOrDefault(method => Fulfills(method, held => Among(held, grasshopper.InputDeclarations)))?
                .DeclaringSyntaxReferences.FirstOrDefault()?.GetSyntax(analysis.CancellationToken) is { } body
            && analysis.Compilation.GetSemanticModel(body.SyntaxTree).GetOperation(body, analysis.CancellationToken) is { } added
            ? [.. Added(added, adder, accesses)]
            : [];

    private static IEnumerable<IFieldSymbol?> Added(IOperation body, INamedTypeSymbol adder, ImmutableArray<IFieldSymbol> accesses)
        => body.Descendants().OfType<IInvocationOperation>().Where(call => Derives(call.Instance?.Type, adder)).OrderBy(static call => call.Syntax.SpanStart)
            .TakeWhile(call => Chain(call.Parent, static held => held.Parent).TakeWhile(held => held != body).All(static held => held is IExpressionStatementOperation or IBlockOperation))
            .Select(call => call.Arguments.FirstOrDefault(argument => accesses.Any(access => Same(argument.Parameter?.Type, access.ContainingType)))?.Value.ConstantValue
                is { HasValue: true, Value: var value }
                ? accesses.FirstOrDefault(access => Equals(access.ConstantValue, value))
                : null);

    private sealed record Fitting(Host Host) {
        internal ImmutableDictionary<ISymbol, ISymbol> Reads { get; } = (
            from row in new[] {
                (Access: "F:Grasshopper2.Parameters.Access.Item", Read: "M:Grasshopper2.Components.IDataAccess.GetItem``1(System.Int32,``0@)"),
                (Access: "F:Grasshopper2.Parameters.Access.Twig", Read: "M:Grasshopper2.Components.IDataAccess.GetTwig``1(System.Int32,Grasshopper2.Data.Twig{``0}@)"),
                (Access: "F:Grasshopper2.Parameters.Access.Tree", Read: "M:Grasshopper2.Components.IDataAccess.GetTree``1(System.Int32,Grasshopper2.Data.Tree{``0}@)"),
            }
            from access in Host.Members(row.Access)
            from read in Host.Members(row.Read)
            select (Access: access, Read: read)).ToImmutableDictionary(static row => row.Access, static row => row.Read, SymbolEqualityComparer.Default);
    }
}

public sealed class UnitScalingResultRule() : RuleSource(Descriptors.s_unitScalingResult) {
    internal override IEnumerable<Rule> Rules(Host host)
        => [
            new Rule.Call(host.Table(static held => new GrasshopperSdk(held)).UnitScales, (found, analysis) => {
                if (found is IInvocationOperation call && Branched(call, host, analysis))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_unitScalingResult, Named(call), call.TargetMethod.Name));
            }),
        ];

    private static bool Branched(IInvocationOperation call, Host host, OperationAnalysisContext analysis)
        => Tested(call) || Consumer(call) switch {
            IVariableInitializerOperation { Parent: IVariableDeclaratorOperation declarator } => Retested(declarator, call, host, analysis),
            ISimpleAssignmentOperation { Target: ILocalReferenceOperation } assignment => Retested(assignment, call, host, analysis),
            _ => false,
        };

    private static bool Retested(IOperation write, IOperation within, Host host, OperationAnalysisContext analysis)
        => host.Flow(within, analysis.GetControlFlowGraph()).Reads(write).Any(Tested);

    private static bool Tested(IOperation value)
        => Chain(value, static held => Consumer(held) is { } outer && Joins(outer) ? outer : null).Last() is var tested
        && Consumer(tested) switch {
            IConditionalOperation { Condition: var condition } => Stripped(condition) == tested,
            IWhileLoopOperation { Condition: { } condition } => Stripped(condition) == tested,
            _ => false,
        };

    private static bool Joins(IOperation outer)
        => outer is IUnaryOperation { OperatorKind: UnaryOperatorKind.Not } or IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.ConditionalOr }
            or IIsPatternOperation;
}
