using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Analyzers.Rhino;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class CachedInstanceRule() : RuleSource(Descriptors.s_cachedInstance) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        RhinoSdk sdk = host.Table(static held => new RhinoSdk(held));
        if (sdk.SharedInstances.IsEmpty) return [];

        EffectSdk effects = host.Table(static held => new EffectSdk(held));
        ImmutableArray<ISymbol> uses = [
            .. effects.Uses.Where(static use => use is IMethodSymbol { Parameters.Length: 1 }),
            .. host.Members("O:LanguageExt.Prelude.useMaybe", "O:LanguageExt.Prelude.useAsync"),
        ];
        ImmutableArray<ISymbol> lifts = [
            .. effects.Lifts,
            .. host.Members("O:LanguageExt.IO.liftAsync", "O:LanguageExt.IO.liftVAsync"),
        ];

        void Find(IOperation found, OperationAnalysisContext analysis) {
            if (found.SemanticModel is not { } model) return;
            IOperation? ReceiverOf(IOperation? instance) => instance is IConditionalAccessInstanceOperation tested
                ? Ancestor<IConditionalAccessOperation>(tested, access => access.Operation.Syntax == tested.Syntax)?.Operation
                : instance;
            IEnumerable<IOperation> resources = found switch {
                IInvocationOperation call when Among(call.TargetMethod, uses) => call.Arguments.Select(static argument => argument.Value),
                IInvocationOperation call when ReceiverOf(call.Instance) is { } receiver => [receiver],
                IMethodReferenceOperation reference when ReceiverOf(reference.Instance) is { } receiver => [receiver],
                IUsingOperation { Resources: not IVariableDeclarationGroupOperation and var resource } => [resource],
                IUsingOperation { Resources: IVariableDeclarationGroupOperation group } => Initializers(group),
                IUsingDeclarationOperation declaration => Initializers(declaration.DeclarationGroup),
                _ => [],
            };

            foreach (IOperation resource in resources) {
                Flow flow = host.Flow(resource, analysis.GetControlFlowGraph(), analysis.CancellationToken);
                ImmutableArray<ISymbol?> origins = [
                    .. Reached(
                        [(Value: resource, Origin: false)],
                        row => row.Origin
                            ? row.Value switch {
                                IInvocationOperation call when Among(call.TargetMethod, lifts) && Argument(call, 0) is { } held => [(held, false)],
                                IAwaitOperation { Operation: var held } => [(held, false)],
                                IAnonymousFunctionOperation function => function.Body
                                    .Descendants(static held => held is not (IAnonymousFunctionOperation or ILocalFunctionOperation))
                                    .OfType<IReturnOperation>().Select(static returned => returned.ReturnedValue).OfType<IOperation>().Select(static value => (value, false)),
                                _ => [],
                            }
                            : flow.Origins(row.Value).Select(static value => (value, true)))
                        .Where(static row => row.Origin && row.Value is not (IAwaitOperation or IAnonymousFunctionOperation))
                        .Select(static row => Target(row.Value))
                        .Where(member => !Among(member, lifts)),
                ];
                if (origins.FirstOrDefault(member => Among(member, sdk.SharedInstances)) is not { } cached) continue;
                ImmutableArray<Edit> edits = origins.All(member => Among(member, sdk.SharedInstances)) ? found switch {
                    IUsingDeclarationOperation { Syntax: LocalDeclarationStatementSyntax { AwaitKeyword.RawKind: 0, Declaration: { Variables.Count: 1 } declaration } statement }
                        when statement.UsingKeyword.TrailingTrivia.All(static trivia => trivia.IsKind(SyntaxKind.WhitespaceTrivia))
                        => [Edits.Replace(statement, $"{declaration}{statement.SemicolonToken}")],
                    IInvocationOperation when Stripped(resource) is ILocalReferenceOperation or IParameterReferenceOperation
                        && resource is not IConversionOperation { IsImplicit: false }
                        && Consumer(found) is IExpressionStatementOperation { Parent: IBlockOperation, Syntax: ExpressionStatementSyntax statement }
                        => [Edits.Remove(statement, analysis.CancellationToken)],
                    _ => [],
                } : [];
                analysis.ReportDiagnostic(Descriptors.s_cachedInstance.With(
                    resource.Syntax.GetLocation(), model, edits, analysis.CancellationToken, resource.Syntax, Label(cached)));
            }
        }

        return [
            new Rule.Call([
                .. sdk.Disposals,
                .. uses,
            ], Find),
            new Rule.Operation([OperationKind.Using, OperationKind.UsingDeclaration], Find),
        ];

        static IEnumerable<IOperation> Initializers(IVariableDeclarationGroupOperation declared)
            => from declaration in declared.Declarations
               from declarator in declaration.Declarators
               let initializer = declarator.Initializer ?? declaration.Initializer
               where initializer is not null
               select initializer.Value;
    }
}

public sealed class BackgroundControlRule() : RuleSource(Descriptors.s_backgroundControl) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
        => host.Table(static held => new RhinoSdk(held)) is var sdk
            && (sdk.Control is not null || !sdk.ThreadBound.IsEmpty || !sdk.ObjectEdits.IsEmpty)
            ? [new Rule.Assembly(() => new Pooled(host, host.Table(static held => new CallGraph(held)), sdk))]
            : [];

    private sealed record Pooled(Host Host, CallGraph Graph, RhinoSdk Sdk) : Ledger {
        private readonly ImmutableArray<ISymbol> _factories = Host.Members(
            $"O:{typeof(TaskFactory).FullName}.{nameof(TaskFactory.StartNew)}", $"O:{typeof(TaskFactory<>).FullName}.{nameof(TaskFactory<>.StartNew)}");

        private readonly ImmutableArray<ISymbol> _defaultScheduler = Host.Members($"P:{typeof(TaskScheduler).FullName}.{nameof(TaskScheduler.Default)}");

        private readonly INamedTypeSymbol? _scheduler = Host.Type(typeof(TaskScheduler));

        private readonly ImmutableArray<ISymbol> _watcherConstructor = Host.Members("M:Rhino.EventWatcher.#ctor(System.Boolean)");

        private readonly ConcurrentDictionary<ISymbol, string> _pooled = new(SymbolEqualityComparer.Default);

        private readonly ConcurrentDictionary<ISymbol, string> _watching = new(SymbolEqualityComparer.Default);

        private readonly ConcurrentDictionary<(SyntaxTree Tree, TextSpan Span), byte> _guarded = new();

        internal override ImmutableArray<OperationKind> Kinds => CallGraph.s_kinds;

        internal override void See(IOperation found, OperationAnalysisContext analysis) {
            Graph.See(found, analysis);
            Flow? flow = null;
            Flow Within() => flow ??= Host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken);
            bool PoolScheduler(IOperation scheduler)
                => Within().Origins(scheduler) is { IsEmpty: false } schedulers && schedulers.All(origin => Among(Target(origin), _defaultScheduler));
            if (found is IInvocationOperation call && Among(call.TargetMethod, _factories)
                && (call.Arguments.FirstOrDefault(argument => Same(argument.Parameter?.Type, _scheduler)) is { Value: var scheduler }
                    ? PoolScheduler(scheduler)
                    : call.Instance is { } factory && Within().Origins(factory) is { IsEmpty: false } factories
                        && factories.All(created => created is IObjectCreationOperation construction
                            && construction.Arguments.FirstOrDefault(argument => Same(argument.Parameter?.Type, _scheduler)) is { Value: var inherited }
                            && PoolScheduler(inherited)))) {
                foreach (IMethodSymbol body in call.Arguments.Where(static argument => argument.Parameter?.Type.TypeKind is TypeKind.Delegate)
                    .SelectMany(argument => Graph.Targets(argument.Value, analysis)))
                    _pooled.TryAdd(body, Label(call.TargetMethod));
            }

            if (found is IEventAssignmentOperation { Adds: true, EventReference: IEventReferenceOperation { Event: var raised, Instance: { } watcher }, HandlerValue: var handler }
                && Among(raised, Sdk.Watchers)
                && Within().Origins(watcher).Any(origin
                    => origin is IObjectCreationOperation { Constructor: { } constructor, Arguments: [{ Value.ConstantValue: { HasValue: true, Value: true } }] }
                    && Among(constructor, _watcherConstructor))) {
                foreach (IMethodSymbol body in Graph.Targets(handler, analysis)) _watching.TryAdd(body, Label(raised));
            }

            if (Target(found) is { } member && (Sdk.Bound(member) || Among(member, Sdk.ObjectEdits))
                && Within().Guarded(found, (condition, outcome) => Among(Target(Stripped(condition)), outcome ? Sdk.IsOnMainThread : Sdk.InvokeRequired)))
                _guarded.TryAdd((found.Syntax.SyntaxTree, found.Syntax.Span), 0);
        }

        internal override void Close(CompilationAnalysisContext end) {
            IEnumerable<(ISymbol Body, string Source)> callbacks =
                from overloads in Sdk.Backgrounds.Where(member => !Among(member, _factories)).GroupBy(Label, StringComparer.Ordinal)
                let members = overloads.ToImmutableArray()
                from body in Graph.Given(taker => Among(taker, members))
                select (body, overloads.Key);
            ILookup<ISymbol, string> workers = callbacks.Concat(_pooled.Select(static row => (Body: row.Key, Source: row.Value)))
                .ToLookup(static row => row.Body, static row => row.Source, SymbolEqualityComparer.Default);
            bool Dispatched(ISymbol member) => Among(member, Sdk.Dispatchers);

            foreach ((SyntaxReference Site, string Source) finding in
                (from row in Graph.Reached(workers.Select(static held => held.Key), Sdk.Bound, Dispatched)
                 from source in workers[row.Root]
                 select (row.Site, Source: source))
                .Concat(
                    from row in Graph.Reached(_watching.Keys, member => Sdk.Bound(member) || Among(member, Sdk.ObjectEdits), Dispatched)
                    select (row.Site, Source: _watching[row.Root]))
                .Where(row => !_guarded.ContainsKey((row.Site.SyntaxTree, row.Site.Span)))
                .GroupBy(static row => Location.Create(row.Site.SyntaxTree, row.Site.Span))
                .Select(static rows => rows.OrderBy(static row => row.Source, StringComparer.Ordinal).First()))
                end.ReportDiagnostic(Diagnostic.Create(
                    Descriptors.s_backgroundControl, Location.Create(finding.Site.SyntaxTree, finding.Site.Span),
                    finding.Site.GetSyntax(end.CancellationToken), finding.Source));
        }
    }
}

public sealed class PlatformTwinRule() : RuleSource(Descriptors.s_platformTwin) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        RhinoSdk sdk = host.Table(static held => new RhinoSdk(held));
        ImmutableArray<ISymbol> style = host.Members("M:Grasshopper2.Eto.Drawing.TextRendering.WithResolutionIndependentText(Eto.Drawing.Font)", "P:Eto.Widget.Style");
        IFieldSymbol? resolution = host.Members("F:Grasshopper2.Eto.Drawing.TextRendering.ResolutionIndependentStyle").OfType<IFieldSymbol>().SingleOrDefault();
        ImmutableArray<ISymbol> systemFonts = host.Members("T:Eto.Drawing.SystemFonts");
        ImmutableArray<ISymbol> cachedFonts = [.. systemFonts, .. host.Members("T:Eto.Drawing.Fonts")];
        ImmutableArray<ISymbol> osFonts = host.Members("T:Grasshopper2.Eto.Drawing.OsFonts");
        INamedTypeSymbol? standardFonts = host.Type("T:Grasshopper2.Eto.Drawing.StandardFonts");
        INamedTypeSymbol? font = host.Type("T:Eto.Drawing.Font");
        ImmutableArray<ISymbol> lineHeights = host.Members("P:Eto.Drawing.Font.LineHeight");
        ISymbol? computeLineHeight = host.Members("M:Grasshopper2.Extensions.EtoFormsMenuExtensionMethods.ComputeLineHeight(Eto.Drawing.Font)").FirstOrDefault();
        ImmutableArray<ISymbol> redraws = host.Members("M:Rhino.DocObjects.Tables.ViewTable.Redraw");
        ISymbol? redrawImmediately = host.Members("M:Grasshopper2.Extensions.RhinoCommonExtensionMethods.RedrawAndReturnImmediately(Rhino.RhinoDoc)").FirstOrDefault();
        ImmutableArray<ISymbol> process = host.Table(static held => new GrasshopperSdk(held)).Processes;
        ImmutableArray<ISymbol> mac = host.Members("P:Rhino.Runtime.HostUtils.RunningOnOSX", "M:System.OperatingSystem.IsMacOS");
        ImmutableArray<ISymbol> command = host.Members("F:Eto.Forms.Keys.Application");
        ImmutableArray<ISymbol> control = host.Members("F:Eto.Forms.Keys.Control");
        ImmutableArray<ISymbol> flags = host.Members($"M:{typeof(Enum).FullName}.{nameof(Enum.HasFlag)}(System.Enum)");
        ISymbol? includes = host.Members("M:Grasshopper2.Extensions.KeyboardExtensionMethods.HasCommand(Eto.Forms.Keys)").FirstOrDefault();
        ISymbol? equals = host.Members("M:Grasshopper2.Extensions.KeyboardExtensionMethods.IsControl(Eto.Forms.Keys)").FirstOrDefault();

        bool Modifiers(IOperation condition, IOperation positive, IOperation negative)
            => Stripped(condition) switch {
                IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var inner } => Modifiers(inner, negative, positive),
                var test => Among(Target(test), mac) && Among(Target(Stripped(positive)), command) && Among(Target(Stripped(negative)), control),
            };
        bool Selection(IOperation found)
            => Stripped(found) is IConditionalOperation { Condition: var test, WhenTrue: var onMac, WhenFalse: { } elsewhere }
            && Modifiers(test, onMac, elsewhere);
        bool LogicalFont(IOperation origin)
            => Target(origin) is IMethodSymbol method && Same(method.ReturnType, font)
            && (Same(method.ContainingType, standardFonts) || Among(method, style));

        return [
            new Rule.Call(style, (found, analysis) => {
                if ((found switch {
                    IInvocationOperation call => Receiver(call),
                    IPropertyReferenceOperation { Instance: var instance, Parent: ISimpleAssignmentOperation set } when set.Target == found
                        && resolution is { ConstantValue: string name } && set.Value.ConstantValue is { HasValue: true, Value: string requested }
                        && string.Equals(name, requested, StringComparison.Ordinal) => instance,
                    _ => null,
                }) is { } receiver
                    && host.Flow(receiver, analysis.GetControlFlowGraph(), analysis.CancellationToken).Origins(receiver)
                        .Select(Target).FirstOrDefault(member => Among(member?.ContainingType, cachedFonts) && Among(member, sdk.SharedInstances)) is { } cached)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_platformTwin, receiver.Syntax.GetLocation(), receiver.Syntax,
                        Among(cached.ContainingType, systemFonts) && osFonts is [var owned] ? owned.Name : font?.Name ?? "Font",
                        "the resolution-independent style mutates a font shared by other callers"));
            }),
            new Rule.Call(lineHeights, (found, analysis) => {
                if (computeLineHeight is not null && found is IPropertyReferenceOperation { Instance: { } receiver }
                    && host.Flow(receiver, analysis.GetControlFlowGraph(), analysis.CancellationToken).Origins(receiver) is { IsEmpty: false } origins
                    && origins.All(LogicalFont))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_platformTwin, found.Syntax.GetLocation(), found.Syntax, Label(computeLineHeight),
                        "the Grasshopper font is measured in logical pixels"));
            }),
            new Rule.Call(redraws, (found, analysis) => {
                if (redrawImmediately is not null && Overridden(analysis.ContainingSymbol).Any(member => Among(member, process))
                    && !Inside<IAnonymousFunctionOperation>(found) && !Inside<ILocalFunctionOperation>(found))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_platformTwin, found.Syntax.GetLocation(), found.Syntax, Label(redrawImmediately),
                        "Grasshopper schedules viewport redraws"));
            }),
            new Rule.Call(flags, (found, analysis) => {
                if (includes is not null && found is IInvocationOperation { Instance: { } keys } call && Same(Stripped(keys).Type, command.FirstOrDefault()?.ContainingType)
                    && Argument(call, 0) is { } mask && Selection(mask))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_platformTwin, call.Syntax.GetLocation(), call.Syntax, Label(includes),
                        "the SDK tests the platform modifier while allowing additional modifiers"));
            }),
            new Rule.Operation([OperationKind.Binary], (found, analysis) => {
                if (equals is not null && found is IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals, OperatorMethod: null } comparison
                    && (Selection(comparison.LeftOperand) || Selection(comparison.RightOperand)))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_platformTwin, comparison.Syntax.GetLocation(), comparison.Syntax, Label(equals),
                        "the SDK tests for exactly the platform modifier"));
            }),
        ];
    }
}
