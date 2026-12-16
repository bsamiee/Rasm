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

    internal override ImmutableArray<OperationKind> Kinds { get; } = [.. CallGraph.s_kinds, OperationKind.SimpleAssignment, OperationKind.DeconstructionAssignment];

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
        => held switch {
            ISimpleAssignmentOperation { Target: var target } => Threaded(target),
            IDeconstructionAssignmentOperation { Target: ITupleOperation { Elements: var targets } } => targets.Any(Threaded),
            _ => false,
        } && Own(held);

    private bool Threaded(IOperation target)
        => target is IPropertyReferenceOperation { Property: var property, Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } }
        && Same(property, Threading);

    private IOperation? Mode(IOperation set)
        => set switch {
            ISimpleAssignmentOperation { Value: var value } => value,
            IDeconstructionAssignmentOperation { Target: ITupleOperation { Elements: var targets }, Value: var value }
                when Stripped(value) is ITupleOperation { Elements: var values } && targets.Length == values.Length
                => targets.Zip(values, (target, given) => Threaded(target) ? given : null).OfType<IOperation>().FirstOrDefault(),
            _ => null,
        };

    private ImmutableArray<bool?> Modes(IOperation found, OperationAnalysisContext analysis) {
        Flow flow = Host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken);
        return [
            .. Root(found).Descendants().Where(Sets).Where(set => flow.Exits(set, Sets)).Select(set => (bool?)Chosen(flow, set, analysis.CancellationToken))
                .Concat(flow.Before(Root(found), Sets).FromEntry ? [null] : []).Distinct(),
        ];
    }

    private bool Chosen(Flow flow, IOperation set, CancellationToken token)
        => Mode(set) is { } value && flow.Origins(value) is { IsEmpty: false } origins
        && origins.All(origin => Settled(origin, token) is { HasValue: true, Value: var mode } && Equals(mode, Interface.ConstantValue));

    private static Optional<object?> Settled(IOperation origin, CancellationToken token)
        => origin switch {
            { ConstantValue.HasValue: true } => origin.ConstantValue,
            IFieldReferenceOperation { Field: { IsStatic: true, IsReadOnly: true, DeclaringSyntaxReferences: [var declared] }, SemanticModel: { } model }
                when declared.SyntaxTree == model.SyntaxTree && declared.GetSyntax(token) is VariableDeclaratorSyntax { Initializer.Value: var value }
                => model.GetConstantValue(value, token),
            _ => default,
        };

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

file sealed record ParallelSolves(Host Host, GrasshopperSdk Grasshopper) : Ledger {
    internal override ImmutableArray<OperationKind> Kinds => CallGraph.s_kinds;

    private CallGraph Graph => Host.Table(static held => new CallGraph(held));

    internal override void See(IOperation found, OperationAnalysisContext analysis) => Graph.See(found, analysis);

    internal override void Close(CompilationAnalysisContext end) {
        foreach (Diagnostic finding in (
            from row in Graph.Reached([.. Graph.Implementations(Grasshopper.Processes).Select(static row => row.Method)], held => Among(held, Grasshopper.Parallels), static _ => false)
            group row by row.Site.SyntaxTree into tree
            let model = end.Compilation.GetSemanticModel(tree.Key)
            from node in tree.Select(row => row.Site.GetSyntax(end.CancellationToken)).Distinct()
            select model.GetOperation(node, end.CancellationToken) is IInvocationOperation call
                ? Diagnostic.Create(Descriptors.s_unbudgetedParallel, Named(call), Label(call.TargetMethod))
                : null).OfType<Diagnostic>())
            end.ReportDiagnostic(finding);
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class UiThreadReadRule() : RuleSource(Descriptors.s_uiThreadRead) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
        => host.Table(static held => new GrasshopperSdk(held)) is { Processes.IsEmpty: false, Threading: [IPropertySymbol threading, ..], InterfaceThread: { } single } grasshopper
            ? [new Rule.Assembly(() => new SolverReads(host, grasshopper, host.Table(static held => new RhinoSdk(held)), threading, single))]
            : [];
}

public sealed class UiThreadSolveRule() : RuleSource(Descriptors.s_uiThreadSolve) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
        => host.Table(static held => new GrasshopperSdk(held)) is { Waits.IsEmpty: false } grasshopper
            ? [new Rule.Assembly(() => new UiSolves(host, grasshopper, host.Table(static held => new RhinoSdk(held))))]
            : [];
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
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
        => host.Table(static held => new GrasshopperSdk(held)) is { Component: { } component, Reads.IsEmpty: false } grasshopper
            ? [
                new Rule.Call(host.Table(static held => new RhinoSdk(held)).GeometryEdits, (found, analysis) => {
                    if (found is IInvocationOperation { Instance: { } receiver } call
                        && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken).Origins(receiver, held => Inward(held, component))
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
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
        => host.Table(static held => new GrasshopperSdk(held)) is { Processes.IsEmpty: false, Parallels.IsEmpty: false } grasshopper
            ? [new Rule.Assembly(() => new ParallelSolves(host, grasshopper))]
            : [];
}

public sealed class UnstoredObjectRule() : RuleSource(Descriptors.s_unstoredObject) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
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
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        ConcurrentDictionary<INamedTypeSymbol, ImmutableArray<IFieldSymbol?>> declared = new(SymbolEqualityComparer.Default);
        return host.Table(static held => new GrasshopperSdk(held)) is
            { Component: { } component, InputAdder: { } adder, InputDeclarations.IsEmpty: false, Fits: { IsEmpty: false } fitting } grasshopper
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
            && analysis.Compilation.GetSemanticModel(body.SyntaxTree).GetOperation(body, analysis.CancellationToken) is IMethodBodyOperation { BlockBody: var block, ExpressionBody: var expression }
            ? Placed(block?.Operations ?? expression?.Operations ?? [], adder, accesses).Inputs
            : [];

    private static (ImmutableArray<IFieldSymbol?> Inputs, bool Open) Placed(IEnumerable<IOperation> steps, INamedTypeSymbol adder, ImmutableArray<IFieldSymbol> accesses)
        => steps.Aggregate((Inputs: ImmutableArray<IFieldSymbol?>.Empty, Open: true), (held, step) => held.Open ? Joined(held.Inputs, Step(step, adder, accesses)) : held);

    private static (ImmutableArray<IFieldSymbol?> Inputs, bool Open) Joined(ImmutableArray<IFieldSymbol?> before, (ImmutableArray<IFieldSymbol?> Inputs, bool Open) step)
        => (before.AddRange(step.Inputs), step.Open);

    private static (ImmutableArray<IFieldSymbol?> Inputs, bool Open) Step(IOperation step, INamedTypeSymbol adder, ImmutableArray<IFieldSymbol> accesses)
        => step switch {
            IBlockOperation { Operations: var nested } => Placed(nested, adder, accesses),
            IConditionalOperation { WhenTrue: var chosen, WhenFalse: { } otherwise } when (Placed([chosen], adder, accesses), Placed([otherwise], adder, accesses)) is var (left, right)
                => left.Open && right.Open && left.Inputs.Length == right.Inputs.Length
                    ? ([.. left.Inputs.Zip(right.Inputs, static (one, other) => SymbolEqualityComparer.Default.Equals(one, other) ? one : null)], true)
                    : ([], false),
            _ => Adds(step, adder).ToImmutableArray() switch {
                var adds when adds.All(call => Fluent(call, step)) => ([.. adds.OrderBy(static call => Named(call).SourceSpan.Start).Select(call => Access(call, accesses))], true),
                _ => ([], false),
            },
        };

    private static IEnumerable<IInvocationOperation> Adds(IOperation step, INamedTypeSymbol adder)
        => step.DescendantsAndSelf().OfType<IInvocationOperation>().Where(call => Derives(call.Instance?.Type, adder));

    private static bool Fluent(IInvocationOperation call, IOperation step)
        => Chain(call.Parent, static held => held.Parent).TakeWhile(held => held != step.Parent)
            .All(static held => held is IExpressionStatementOperation or IInvocationOperation or IConversionOperation { IsImplicit: true });

    private static IFieldSymbol? Access(IInvocationOperation call, ImmutableArray<IFieldSymbol> accesses)
        => call.Arguments.FirstOrDefault(argument => accesses.Any(access => Same(argument.Parameter?.Type, access.ContainingType)))?.Value.ConstantValue
            is { HasValue: true, Value: var value }
            ? accesses.FirstOrDefault(access => Equals(access.ConstantValue, value))
            : null;
}

public sealed class UnitScalingResultRule() : RuleSource(Descriptors.s_unitScalingResult) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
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
        => host.Flow(within, analysis.GetControlFlowGraph(), analysis.CancellationToken).Reads(write).Any(Tested);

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

public sealed class RejectedDeclarationRule() : RuleSource(Descriptors.s_rejectedDeclaration) {
    private const string Skipped = "never adds it as a conversion";

    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        GrasshopperSdk sdk = host.Table(static held => new GrasshopperSdk(held));
        void Report(Action<Diagnostic> report, Location site, object shown, string what, string outcome)
            => report(Diagnostic.Create(Descriptors.s_rejectedDeclaration, site, shown, what, outcome));
        return sdk.Component is null ? [] : [
            new Rule.Symbol([SymbolKind.Method], (symbol, analysis) => {
                if (symbol is IMethodSymbol method && Marked(method, sdk.Merit) is { } mark && Converted(method, mark, sdk) is { } what)
                    Report(analysis.ReportDiagnostic, method.Locations[0], method.Name, what, Skipped);
            }),
            new Rule.Symbol([SymbolKind.NamedType], (symbol, analysis) => {
                if (symbol is INamedTypeSymbol { TypeKind: TypeKind.Class, IsAbstract: false } type)
                    foreach ((string what, string outcome) in Assisted(type, sdk))
                        Report(analysis.ReportDiagnostic, type.Locations[0], type.Name, what, outcome);
            }),
            new Rule.Symbol([SymbolKind.Field, SymbolKind.Property], (symbol, analysis) => {
                if (symbol is { IsStatic: false } && Typed(symbol) is INamedTypeSymbol { OriginalDefinition: var held } && Same(held, sdk.Setting))
                    Report(analysis.ReportDiagnostic, symbol.Locations[0], symbol.Name, "holds a `Setting` on each instance", "never registers it");
            }),
            new Rule.Body(analysis => {
                if (analysis.OwningSymbol is IMethodSymbol { IsOverride: true } method && Overridden(method).Last() is IMethodSymbol { IsVirtual: true } declared
                    && sdk.Harvested.Any(root => Same(declared.ContainingType, root)) && analysis.OperationBlocks is [IBlockOperation body, ..] && Idle(body, method))
                    Report(analysis.ReportDiagnostic, method.Locations[0], method.Name, "overrides its base with a body that does nothing", "advertises a capability it lacks");
            }),
            new Rule.Call(sdk.Registrations, (found, analysis) => {
                if (found is IInvocationOperation call && Discarded(call))
                    Report(analysis.ReportDiagnostic, call.Syntax.GetLocation(), Label(call.TargetMethod), "drops the `bool` that says whether it registered", "logs the refusal and goes on");
            }),
            new Rule.Call(sdk.Errors, (found, analysis) => {
                if (found is IInvocationOperation call && Argument(call, 2) is { ConstantValue.HasValue: false } message)
                    Report(analysis.ReportDiagnostic, message.Syntax.GetLocation(), Label(call.TargetMethod), "formats a message it did not write through `string.Format`", "throws `FormatException` for each brace in it");
            }),
            new Rule.Call([.. sdk.Setting?.InstanceConstructors ?? []], (found, analysis) => {
                if (found is IObjectCreationOperation { Type: INamedTypeSymbol { TypeArguments: [var held] } } && !Readable(held, sdk))
                    Report(analysis.ReportDiagnostic, found.Syntax.GetLocation(), found.Syntax, $"holds `{held.Name}`, which `Setting<T>.Read` cannot read", "throws `NotSupportedException` on its first read");
            }),
            new Rule.Operation([OperationKind.SimpleAssignment], (found, analysis) => {
                if (found is ISimpleAssignmentOperation { Target: IFieldReferenceOperation { Field: var field } target } && Among(field, sdk.SandBox))
                    Report(analysis.ReportDiagnostic, found.Syntax.GetLocation(), target.Syntax, "is assigned in place of `+=`", "drops every other handler");
            }),
            new Rule.Call(sdk.Adders, (found, analysis) => {
                if (found is IInvocationOperation call && call.Arguments.FirstOrDefault(argument => Same(argument.Parameter?.Type, sdk.Parameter))?.Value is { } given
                    && Stripped(given) is IMemberReferenceOperation { Member.IsStatic: true } shared)
                    Report(analysis.ReportDiagnostic, shared.Syntax.GetLocation(), Label(call.TargetMethod), $"takes the parameter `{shared.Syntax}` every instance shares", "throws `ArgumentException` when a second component adds it");
            }),
            new Rule.Call(sdk.Named, (found, analysis) => {
                if (found is IObjectCreationOperation creation
                    && creation.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 1)?.Value is { ConstantValue: { HasValue: true, Value: string { Length: > 0 and <= 3 } } } code)
                    Report(analysis.ReportDiagnostic, code.Syntax.GetLocation(), found.Syntax, $"stores the code {code.Syntax} as its user name", "never replaces it with the full name");
            }),
            new Rule.Call(sdk.Undoable, (found, analysis) => {
                if (found is IInvocationOperation call && call.Arguments.FirstOrDefault(argument => Same(argument.Parameter?.Type, sdk.Undo)) is { } omitted
                    && (omitted.ArgumentKind is ArgumentKind.DefaultValue || Null(omitted.Value))
                    && Root(call).Descendants().Any(held => held is ILocalReferenceOperation or IParameterReferenceOperation && Same(held.Type, sdk.Undo)))
                    Report(analysis.ReportDiagnostic, call.Syntax.GetLocation(), Label(call.TargetMethod), "takes no undo list beside the one this member commits", "leaves this edit out of that undo record");
            }),
        ];
    }

    private static string? Converted(IMethodSymbol method, AttributeData mark, GrasshopperSdk sdk)
        => method switch {
            { ReturnsVoid: false } => "returns a value",
            { IsGenericMethod: true } => "is generic",
            { Parameters: not [{ RefKind: RefKind.None }, { RefKind: RefKind.Out }] } => "takes other than one input and one `out` result",
            { Parameters: [var input, var output] } when SymbolEqualityComparer.Default.Equals(input.Type, output.Type) => "converts a type to itself",
            _ when mark.ConstructorArguments is [{ Value: var merit }] && sdk.Zilch.Any(zilch => Equals(zilch.ConstantValue, merit)) => "has merit `Zilch`",
            _ => null,
        };

    private static IEnumerable<(string What, string Outcome)> Assisted(INamedTypeSymbol type, GrasshopperSdk sdk) {
        ImmutableArray<ISymbol> overrides = [
            .. Bases(type).TakeWhile(held => !sdk.Harvested.Any(root => Same(held.OriginalDefinition, root)))
                .SelectMany(static held => held.GetMembers()).OfType<IMethodSymbol>().Where(static method => method.IsOverride).Select(static method => Overridden(method).Last()),
        ];
        IEnumerable<(string What, string Outcome)> unharvested
            = Bases(type).Skip(1).Any(held => sdk.Harvested.Any(root => Same(held.OriginalDefinition, root)))
            && (!Exposed(type) || type.IsGenericType || !type.InstanceConstructors.Any(static made => made is { DeclaredAccessibility: Accessibility.Public, Parameters.IsEmpty: true }))
                ? [(What: "is not a public closed type with a public parameterless constructor", Outcome: "never harvests it")]
                : [];
        return [
            .. unharvested,
            .. from row in sdk.Assistants
               where type.AllInterfaces.Any(face => Same(face.OriginalDefinition, row.Face)) && !Bases(type).Any(held => Same(held.OriginalDefinition, row.Base))
               select (What: $"implements `{row.Face.Name}` without deriving `{row.Base.Name}`", Outcome: "never constructs it as an assistant"),
            .. from pair in sdk.RoundTrips
               where !pair.One.IsEmpty && !pair.Other.IsEmpty
               let one = overrides.Any(held => Among(held, pair.One))
               where one != overrides.Any(held => Among(held, pair.Other))
               let written = (one ? pair.One : pair.Other).First().Name
               let missing = (one ? pair.Other : pair.One).First().Name
               select (What: $"overrides `{written}` without `{missing}`", Outcome: "never round trips its values"),
        ];
    }

    private static bool Idle(IBlockOperation body, IMethodSymbol method)
        => body.Operations.Where(static step => step is not IReturnOperation { ReturnedValue: null, IsImplicit: true }).ToImmutableArray() switch {
            [] => true,
            [IReturnOperation { ReturnedValue: { } value }] => Stripped(value) is IDefaultValueOperation || Null(Stripped(value))
                || (Stripped(value) is IInvocationOperation { Instance: IInstanceReferenceOperation { Syntax: BaseExpressionSyntax }, TargetMethod: var called } && Same(called, method.OverriddenMethod)),
            [IExpressionStatementOperation { Operation: IInvocationOperation { Instance: IInstanceReferenceOperation { Syntax: BaseExpressionSyntax }, TargetMethod: var called } }]
                => Same(called, method.OverriddenMethod),
            _ => false,
        };

    private static bool Readable(ITypeSymbol held, GrasshopperSdk sdk)
        => held.TypeKind is TypeKind.Enum or TypeKind.TypeParameter || sdk.Settled.Any(settled => Same(settled, held)) || (sdk.Storable is { } storable && held.AllInterfaces.Any(face => Same(face, storable)));
}

public sealed class SolveRule() : RuleSource(Descriptors.s_solveWrite, Descriptors.s_uncancelledSolve) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
        => host.Table(static held => new GrasshopperSdk(held)) is { Processes.IsEmpty: false } grasshopper
            ? [new Rule.Assembly(() => new Solves(host.Table(static held => new CallGraph(held)), grasshopper, host.Table(static held => new RhinoSdk(held))))]
            : [];

    private sealed record Solves(CallGraph Graph, GrasshopperSdk Grasshopper, RhinoSdk Rhino) : Ledger {
        private readonly ConcurrentBag<(ISymbol Body, SyntaxReference Loop)> _loops = [];

        internal override ImmutableArray<OperationKind> Kinds { get; } = [.. CallGraph.s_kinds, OperationKind.Loop];

        internal override void See(IOperation found, OperationAnalysisContext analysis) {
            if (found is ILoopOperation loop) {
                if (!Bounded(loop)) _loops.Add((CallGraph.Caller(found, analysis), found.Syntax.GetReference()));
            } else Graph.See(found, analysis);
        }

        internal override void Close(CompilationAnalysisContext end) {
            ImmutableArray<IMethodSymbol> solves = [.. Graph.Implementations(Grasshopper.Processes).Select(static row => row.Method)];
            bool Reaches(IMethodSymbol solve, ISymbol body) => Same(CallGraph.Node(solve), body) || Graph.Reached([solve], member => Same(CallGraph.Node(member), body), static _ => false).Any();
            foreach (Diagnostic finding in
                (from row in Graph.Reached(solves, member => Among(member, Rhino.ObjectEdits) || Among(member, Rhino.Scripts), member => Among(member, Rhino.Dispatchers))
                 select Diagnostic.Create(Descriptors.s_solveWrite, Location.Create(row.Site.SyntaxTree, row.Site.Span), row.Site.GetSyntax(end.CancellationToken), Label(row.Root)))
                .Concat(
                    from solve in solves
                    where !Graph.Reached([solve], member => Among(member, Grasshopper.Tokens), static _ => false).Any()
                    from loop in _loops
                    where Reaches(solve, loop.Body)
                    select Diagnostic.Create(Descriptors.s_uncancelledSolve, Location.Create(loop.Loop.SyntaxTree, loop.Loop.Span), Label(solve))))
                end.ReportDiagnostic(finding);
        }

        private static bool Bounded(ILoopOperation loop)
            => loop is IForLoopOperation { Condition: IBinaryOperation { RightOperand.ConstantValue.HasValue: true } }
            || loop is IForEachLoopOperation { Collection: var items } && Stripped(items) is IArrayCreationOperation or ICollectionExpressionOperation;
    }
}
