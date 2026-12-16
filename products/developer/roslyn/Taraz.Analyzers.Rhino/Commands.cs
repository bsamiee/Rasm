using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Analyzers.Rhino;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class ScriptRunnerRule() : RuleSource(Descriptors.s_scriptRunner, Descriptors.s_scriptInEventWatcher) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
        => host.Table(static host => new RhinoSdk(host)) is { } sdk && (!sdk.Scripts.IsEmpty || !sdk.MenuScripts.IsEmpty)
            ? [new Rule.Assembly(() => new Scripted(host.Table(static host => new CallGraph(host)), sdk))]
            : [];

    private sealed record Scripted(CallGraph Graph, RhinoSdk Sdk) : Ledger {
        private readonly ImmutableHashSet<ISymbol> _posted = [with(DeclarationComparer.s_shared), .. Sdk.Posts];
        private readonly ImmutableHashSet<ISymbol> _background = [with(DeclarationComparer.s_shared), .. Sdk.Backgrounds];
        private readonly ImmutableHashSet<ISymbol> _scripts = [with(DeclarationComparer.s_shared), .. Sdk.Scripts, .. Sdk.MenuScripts];

        internal override ImmutableArray<OperationKind> Kinds => CallGraph.s_kinds;

        internal override void See(IOperation found, OperationAnalysisContext analysis) => Graph.See(found, analysis);

        internal override void Close(CompilationAnalysisContext end) {
            ILookup<SyntaxTree, TextSpan> watched = (
                from row in Graph.Reached(Graph.Given(taker => Among(taker, Sdk.Deletions)), _scripts.Contains, _posted.Contains)
                select row.Site).ToLookup(static site => site.SyntaxTree, static site => site.Span);
            IEnumerable<Diagnostic> watchers
                = from tree in watched
                  from span in tree.Distinct()
                  from watcher in Sdk.Deletions
                  select Diagnostic.Create(Descriptors.s_scriptInEventWatcher, Location.Create(tree.Key, span), Label(watcher));
            ILookup<ISymbol, INamedTypeSymbol> commands = (
                from command in Graph.Implementations(Sdk.RunCommand)
                let style = Bases(command.Type).Select(held => Marked(held, Sdk.CommandStyle)).FirstOrDefault(static held => held is not null)
                where style?.ConstructorArguments is not [{ Value: int flags }] || Sdk.ScriptRunner?.ConstantValue is not int runner || (flags & runner) is 0
                select command).ToLookup(static ISymbol (command) => command.Method, static command => command.Type, SymbolEqualityComparer.Default);
            IEnumerable<ISymbol> scripted = Graph.Reached(commands.Select(static command => command.Key), _scripts.Contains, held
                => _posted.Contains(held) || _background.Contains(held))
                .Where(row => !watched[row.Site.SyntaxTree].Contains(row.Site.Span))
                .Select(static row => row.Root).Distinct(SymbolEqualityComparer.Default);
            IEnumerable<Diagnostic> unstyled
                = from body in scripted
                  from command in commands[body]
                  from location in command.Locations.Where(static site => site.IsInSource).Take(1)
                  select Diagnostic.Create(Descriptors.s_scriptRunner, location, command.Name);

            foreach (Diagnostic finding in watchers.Concat(unstyled)) end.ReportDiagnostic(finding);
        }
    }
}

public sealed class ScriptedMemberRule() : RuleSource(Descriptors.s_scriptedMember) {
    private static readonly char[] s_prefixes = ['_', '-', '\''];

    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        RhinoSdk sdk = host.Table(static host => new RhinoSdk(host));
        ImmutableDictionary<string, string> alternatives = sdk.ScriptedCommands
            .Where(static row => !row.Value.IsEmpty)
            .ToImmutableDictionary(static row => row.Key, static row
                => string.Join("` or `", row.Value.Select(Label).Distinct(StringComparer.Ordinal)), sdk.ScriptedCommands.KeyComparer);
        int length = alternatives.Keys.Select(static name => name.Count(char.IsWhiteSpace) + 1).DefaultIfEmpty().Max();

        return alternatives.IsEmpty ? [] : [
            new Rule.Call(sdk.Scripts, (found, analysis) => {
                if (found is not IInvocationOperation call
                    || call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Type.SpecialType is SpecialType.System_Boolean)
                        is not { Value.ConstantValue: { HasValue: true, Value: false } }
                    || call.Arguments.Where(static argument => argument.Parameter?.Type.SpecialType is SpecialType.System_String)
                        .OrderBy(static argument => argument.Parameter?.Ordinal).ToImmutableArray() is not [var plan, .. var history]
                    || history.Any(static argument => argument.Value.ConstantValue is not { HasValue: true, Value: "" })) return;

                IOperation script = plan.Value;
                ImmutableArray<string?> parts = [.. Pieces(script)];
                int unknown = parts.IndexOf(null);
                string known = string.Concat(unknown < 0 ? parts : parts[..unknown]);
                ImmutableArray<string> tokens = [.. known.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries)];
                ImmutableArray<string> words = [
                    .. (unknown < 0 || known.Length is 0 || char.IsWhiteSpace(known[^1]) ? tokens : tokens.RemoveAt(tokens.Length - 1))
                        .Select(static word => word.TrimStart(s_prefixes)).Where(static word => word.Length > 0).Take(length),
                ];
                (string? Name, string? Target) match = Enumerable.Range(1, words.Length).Reverse()
                    .Select(count => string.Join(" ", words.Take(count)))
                    .Select(name => alternatives.TryGetValue(name, out string? target) ? (Name: name, Target: target) : default)
                    .FirstOrDefault(static row => row.Target is not null);
                if (match.Target is not null)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_scriptedMember, script.Syntax.GetLocation(), Label(call.TargetMethod), match.Name, match.Target));
            }),
        ];
    }

    private static IEnumerable<string?> Pieces(IOperation script)
        => Stripped(script) switch {
            { ConstantValue: { HasValue: true, Value: string text } } => [text],
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Add, OperatorMethod: null, Type.SpecialType: SpecialType.System_String } concat
                => Pieces(concat.LeftOperand).Concat(Pieces(concat.RightOperand)),
            IInterpolatedStringOperation interpolation => interpolation.Parts.Select(static part => part switch {
                IInterpolatedStringTextOperation { Text.ConstantValue.Value: string text } => text,
                IInterpolationOperation { Alignment: null, FormatString: null, Expression.ConstantValue: { HasValue: true, Value: string text } } => text,
                _ => null,
            }),
            _ => [null],
        };
}

public sealed class UnrecordedEditRule() : RuleSource(Descriptors.s_unrecordedEdit) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
        => host.Table(static host => new RhinoSdk(host)) is { ObjectEdits.IsEmpty: false } sdk && (!sdk.Inputs.IsEmpty || !sdk.InputEvents.IsEmpty)
            ? [new Rule.Assembly(() => new Unrecorded(host, host.Table(static host => new CallGraph(host)), sdk))]
            : [];

    private sealed record Unrecorded(Host Host, CallGraph Graph, RhinoSdk Sdk) : Ledger {
        private readonly ImmutableArray<ISymbol> _ends = Host.Members("M:Rhino.RhinoDoc.EndUndoRecord(System.UInt32)");
        private readonly ImmutableArray<ISymbol> _records = Host.Members("O:Rhino.RhinoDocUndoRecord.#ctor");
        private readonly ImmutableArray<ISymbol> _active = Host.Members("P:Rhino.RhinoDoc.UndoRecordingIsActive");
        private readonly ImmutableArray<ISymbol> _serials = Host.Members("P:Rhino.RhinoDoc.CurrentUndoRecordSerialNumber");
        private readonly ImmutableArray<ISymbol> _dispose = Host.Members("M:Rhino.RhinoDocUndoRecord.Dispose", "M:System.IDisposable.Dispose");
        private readonly ConditionalWeakTable<ControlFlowGraph, ImmutableHashSet<ISymbol>> _bodies = new();
        private readonly ConcurrentDictionary<(SyntaxTree Tree, TextSpan Span), byte> _scoped = new();
        private readonly ConcurrentDictionary<(SyntaxTree Tree, TextSpan Span), byte> _writes = new();

        internal override ImmutableArray<OperationKind> Kinds => CallGraph.s_kinds;

        internal override void See(IOperation found, OperationAnalysisContext analysis) {
            Graph.See(found, analysis);
            if (Target(found) is not { } member || Inside<INameOfOperation>(found)) return;

            bool writes = found is IInvocationOperation && Among(member, Sdk.ObjectEdits);
            if (!writes && !Sourced(member) && member is not IMethodSymbol { MethodKind: MethodKind.DelegateInvoke }) return;

            (SyntaxTree SyntaxTree, TextSpan Span) position = (found.Syntax.SyntaxTree, found.Syntax.Span);
            if (writes) _writes.TryAdd(position, 0);

            ControlFlowGraph graph = analysis.GetControlFlowGraph();
            ImmutableHashSet<ISymbol> boundaries = _bodies.GetValue(graph, root => root.OriginalOperation.DescendantsAndSelf()
                .Select(Target).OfType<ISymbol>().Where(held => Among(held, Sdk.UndoRecords) || Among(held, _records)
                    || Among(held, _ends) || Among(held, _active) || Among(held, _serials))
                .ToImmutableHashSet(DeclarationComparer.s_shared));
            if (boundaries.IsEmpty) return;

            Flow flow = Host.Flow(found, graph, analysis.CancellationToken);
            IOperation? document = writes && found is IInvocationOperation { Instance: { } table }
                && flow.Origins(table) is [IPropertyReferenceOperation { Property: var property, Instance: var receiver }] && Among(property, Sdk.Objects)
                ? receiver : null;

            bool Matches(IOperation? value)
                => document is null || (value is not null && (HostFlow.SameOrigin(flow, value, document, static _ => false)
                    || (flow.Origins(value) is [IPropertyReferenceOperation { Property: var serial, Instance: var owner }]
                        && Among(serial, Sdk.Serials) && HostFlow.SameOrigin(flow, owner, document, static _ => false))));

            bool Opens(IOperation held)
                => held switch {
                    IInvocationOperation call when Among(call.TargetMethod, Sdk.UndoRecords) => Matches(call.Instance),
                    IObjectCreationOperation creation when Among(creation.Constructor, _records)
                        && (Ancestor<IUsingOperation>(creation, region => region.Resources.Syntax.Span.Contains(creation.Syntax.Span)) is not { } scope
                            || scope.Body.Syntax.Span.Contains(found.Syntax.Span))
                        && (Ancestor<IUsingDeclarationOperation>(creation, static _ => true)?.Parent is not { } block
                            || block.Syntax.Span.Contains(found.Syntax.Span))
                        => Matches(creation.Arguments.FirstOrDefault(static argument => (argument.Parameter?.Ordinal) is 0)?.Value),
                    _ => false,
                };

            bool Closes(IOperation held)
                => held is IInvocationOperation call && ((Among(call.TargetMethod, _ends) && Matches(call.Instance)
                    && Argument(call, 0)?.ConstantValue is not { HasValue: true, Value: 0u })
                    || (Among(call.TargetMethod, _dispose) && call.Instance is { } record && flow.Origins(record).Any(Opens)));

            (ImmutableArray<IOperation> prior, bool entry) = boundaries.Overlaps(Sdk.UndoRecords) || boundaries.Overlaps(_records) || boundaries.Overlaps(_ends)
                ? flow.Before(found, held => Opens(held) || Closes(held))
                : ([], true);
            bool recorded = (!entry && !prior.IsEmpty && prior.All(Opens))
                || ((boundaries.Overlaps(_active) || boundaries.Overlaps(_serials)) && !prior.Any(Closes) && flow.Guarded(found, (condition, truth) =>
                    (truth && condition is IPropertyReferenceOperation reference && Among(reference.Property, _active) && Matches(reference.Instance))
                    || (HostFlow.UndoState(condition, truth) is (var value, true)
                        && flow.Origins(value) is [IPropertyReferenceOperation { Property: var serial, Instance: var owner }] && Among(serial, _serials) && Matches(owner))));
            if (recorded) _scoped.TryAdd(position, 0);
        }

        internal override void Close(CompilationAnalysisContext end) {
            ILookup<ISymbol, string> roots = Graph.Implementations(Sdk.Inputs).Select(static input => (Body: (ISymbol)input.Method, Shown: Label(input.Method)))
                .Concat(from raised in Sdk.InputEvents from body in Graph.Given(taker => Same(taker, raised)) select (Body: body, Shown: Label(raised)))
                .ToLookup(static root => root.Body, static root => root.Shown, SymbolEqualityComparer.Default);

            bool Recorded(ISymbol body) => Overridden(body).Any(held => Among(held, Sdk.RecordedInputs));
            bool Scoped(CallGraph.Edge edge) => _scoped.ContainsKey((edge.Site.SyntaxTree, edge.Site.Span));

            foreach (IGrouping<((SyntaxTree SyntaxTree, TextSpan Span) position, string Root), SyntaxReference>? group in
                from row in Graph.Reached(roots.Select(static root => root.Key), member => Among(member, Sdk.ObjectEdits), Recorded, Scoped)
                let position = (row.Site.SyntaxTree, row.Site.Span)
                where _writes.ContainsKey(position)
                from root in roots[row.Root]
                group row.Site by (position, Root: root)) {
                SyntaxNode syntax = group.First().GetSyntax(end.CancellationToken);
                end.ReportDiagnostic(Diagnostic.Create(Descriptors.s_unrecordedEdit, syntax.GetLocation(), syntax, group.Key.Root));
            }
        }
    }
}

public sealed class ConstructedPlugInRule() : RuleSource(Descriptors.s_constructedPlugIn) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        if (host.Table(static host => new RhinoSdk(host)).PlugIn is not { } plugIn) return [];

        bool PlugIn(ITypeSymbol? made)
            => made is not null && Reached<ITypeSymbol>([made], static held
                => held is ITypeParameterSymbol parameter ? parameter.ConstraintTypes : [], SymbolEqualityComparer.Default)
                .Any(held => Derives(held, plugIn));

        return [
            new Rule.Operation([OperationKind.ObjectCreation, OperationKind.TypeParameterObjectCreation], (found, analysis) => {
                if (PlugIn(found.Type))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_constructedPlugIn, found.Syntax.GetLocation(), found.Syntax));
            }),
            new Rule.Call(host.Members($"O:{typeof(Activator).FullName}.{nameof(Activator.CreateInstance)}"), (found, analysis) => {
                if (found is IInvocationOperation call
                    && ((call.TargetMethod.TypeArguments is [var generic] && PlugIn(generic))
                        || (Argument(call, 0) is { } given && (Stripped(given) is ITypeOfOperation stated
                            ? PlugIn(stated.TypeOperand)
                            : host.Flow(given, analysis.GetControlFlowGraph(), analysis.CancellationToken).Origins(given) is
                                [ITypeOfOperation { TypeOperand: var resolved }] && PlugIn(resolved)))))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_constructedPlugIn, found.Syntax.GetLocation(), found.Syntax));
            }),
        ];
    }
}

public sealed class UnusableRegistrationRule() : RuleSource(Descriptors.s_unusableRegistration) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        RhinoSdk sdk = host.Table(static host => new RhinoSdk(host));
        ImmutableArray<ISymbol> panels = host.Members("O:Rhino.UI.Panels.RegisterPanel");
        ImmutableArray<ISymbol> providers =
            host.Members("M:Rhino.Render.CustomRenderMeshes.RenderMeshProvider.RegisterProvider(Rhino.Render.CustomRenderMeshes.RenderMeshProvider,Rhino.PlugIns.PlugIn)");
        ImmutableArray<ISymbol> load = host.Members("M:Rhino.PlugIns.PlugIn.OnLoad(System.String@)");
        ImmutableArray<ISymbol> success = host.Members("F:Rhino.PlugIns.LoadReturnCode.Success");
        ImmutableArray<ISymbol> disposal = host.Members("M:Rhino.Render.CustomRenderMeshes.RenderMeshProvider.Dispose", "M:System.IDisposable.Dispose");
        ImmutableArray<ISymbol> enabled = host.Members("P:Rhino.Display.DisplayConduit.Enabled");
        INamedTypeSymbol? guid = host.Type(typeof(Guid));
        INamedTypeSymbol? identified = host.Type(typeof(GuidAttribute));

        string? Refusal(INamedTypeSymbol panel)
            => panel switch { { ContainingType: not null } or { DeclaredAccessibility: not Accessibility.Public } => "is not a public top-level type",
                { IsAbstract: true } => "is abstract",
                { IsUnboundGenericType: true } => "has unbound type parameters",
                _ when !panel.InstanceConstructors.Any(made => made.DeclaredAccessibility is Accessibility.Public && made.Parameters switch {
                    [] => true,
                    [{ RefKind: RefKind.None, Type: var only }] => Same(only, sdk.Document) || only.SpecialType is SpecialType.System_UInt32,
                    [{ RefKind: RefKind.None, Type: var identity }, { RefKind: RefKind.None, Type: var document }] => Same(identity, guid) && Same(document, sdk.Document),
                    _ => false,
                }) => "has no public constructor taking a `Guid` and a `RhinoDoc`, a `RhinoDoc`, a `uint`, or nothing",
                _ when identified is not null && Marked(panel, identified) is null => "has no `GuidAttribute`",
                _ => null,
            };

        return [
            new Rule.Call(panels, (found, analysis) => {
                if (found is IInvocationOperation call && Argument(call, 1) is { } value)
                    foreach (ITypeOfOperation given in Stripped(value) is ITypeOfOperation stated ? [stated]
                        : host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken).Origins(value).OfType<ITypeOfOperation>())
                        if (given.TypeOperand is INamedTypeSymbol panel && Refusal(panel) is { } reason)
                            analysis.ReportDiagnostic(Diagnostic.Create(
                                Descriptors.s_unusableRegistration, value.Syntax.GetLocation(),
                                    Label(call.TargetMethod), panel.Name, reason, "rejects or cannot create the panel"));
            }),
            new Rule.Call(providers, (found, analysis) => {
                if (found is not IInvocationOperation call || Argument(call, 0) is not { } given
                    || Argument(call, 1) is not { } owner
                    || analysis.ContainingSymbol is not IMethodSymbol method || !Fulfills(method, held => Among(held, load))
                    || Ancestor<IOperation>(call, static held => held is IAnonymousFunctionOperation or ILocalFunctionOperation) is not null) return;

                Flow flow = host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken);
                if (flow.Origins(given) is not [IObjectCreationOperation { Type: INamedTypeSymbol provider } created]
                    || flow.Origins(owner) is not [IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }]
                    || !Same(method.ContainingAssembly, provider.ContainingAssembly)
                    || !Containers(provider).OfType<INamedTypeSymbol>().All(static type => type.DeclaredAccessibility is Accessibility.Public)
                    || !provider.InstanceConstructors.Any(static made => made is { DeclaredAccessibility: Accessibility.Public, Parameters.IsEmpty: true })) return;

                IOperation scope = Extent(call);
                ILookup<bool, SyntaxNode> exits = scope.Descendants().OfType<IReturnOperation>().Where(exit => Extent(exit) == scope)
                    .Select(static exit => exit.ReturnedValue).OfType<IOperation>()
                    .ToLookup(result => flow.Origins(result) is { IsEmpty: false } origins && origins.All(origin => Among(Target(origin), success)),
                        static result => result.Syntax);
                ImmutableHashSet<SyntaxNode> refused = [.. exits[false]];
                if (exits.Contains(true)
                    && flow.Exits(call, held => refused.Contains(held.Syntax)
                        || (held is IInvocationOperation release && Among(release.TargetMethod, disposal)
                            && release.Instance is { } item && flow.Origins(item).Any(origin => origin.Syntax == created.Syntax))))
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.s_unusableRegistration, given.Syntax.GetLocation(), Label(call.TargetMethod), provider.Name,
                        "also qualifies for the plug-in assembly scan after `OnLoad` succeeds", "attempts a second registration"));
            }),
            new Rule.Operation([OperationKind.ObjectCreation], (found, analysis) => {
                if (sdk.Conduit is not { } conduit || found is not IObjectCreationOperation { Constructor.IsImplicitlyDeclared: true , Type: INamedTypeSymbol made } creation
                    || !Derives(made, conduit) || Consumer(creation) is not (IExpressionStatementOperation or ISimpleAssignmentOperation { Target: IDiscardOperation })
                    || !Bases(made).TakeWhile(held => !Same(held, conduit)).OfType<INamedTypeSymbol>().All(static type => Sourced(type)
                        && type.InstanceConstructors.All(static constructor => constructor.IsImplicitlyDeclared)
                        && type.GetMembers().All(static member => member.IsStatic || member is not (IFieldSymbol or IPropertySymbol or IEventSymbol)))
                    || (creation.Initializer is { } initializer && initializer.Initializers.Any(step
                        => step is not ISimpleAssignmentOperation { Target: IPropertyReferenceOperation property, Value.ConstantValue.Value: false }
                        || !Among(property.Property, enabled)))) return;

                analysis.ReportDiagnostic(Diagnostic.Create(
                    Descriptors.s_unusableRegistration, creation.Syntax.GetLocation(), creation.Syntax, made.Name,
                    "is discarded without enabling it", "never draws it"));
            }),
        ];
    }
}
