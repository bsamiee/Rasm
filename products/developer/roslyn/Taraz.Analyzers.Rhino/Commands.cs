using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class ScriptRunnerRule() : RuleSource(Descriptors.s_scriptRunner, Descriptors.s_scriptInEventWatcher) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
        => host.Table(static host => new RhinoSdk(host)) is { Scripts.IsEmpty: false } sdk
            ? [new Rule.Assembly(() => new Scripted(host.Table(static host => new CallGraph(host)), sdk))]
            : [];

    private sealed record Scripted(CallGraph Graph, RhinoSdk Sdk) : Ledger {
        private readonly ImmutableArray<ISymbol> _deferring = [.. Sdk.Dispatchers, .. Sdk.Backgrounds];

        private readonly ImmutableArray<ISymbol> _scripts = [.. Sdk.Scripts, .. Sdk.MenuScripts];

        internal override ImmutableArray<OperationKind> Kinds => CallGraph.s_kinds;

        internal override void See(IOperation found, OperationAnalysisContext analysis) => Graph.See(found, analysis);

        internal override void Close(CompilationAnalysisContext end) {
            ImmutableArray<(Location Site, ISymbol Watcher)> watched = [
                .. (from watcher in Sdk.Deletions
                    from row in Graph.Reached(Graph.Given(taker => Same(taker, watcher)), member => Among(member, _scripts), Deferred)
                    select (Site: Location.Create(row.Site.SyntaxTree, row.Site.Span), Watcher: watcher)).Distinct(),
            ];
            IEnumerable<Diagnostic> commands
                = from command in Graph.Implementations(Sdk.RunCommand)
                  where !Runner(command.Type)
                  from row in Graph.Reached([command.Method], member => Among(member, Sdk.Scripts), Deferred)
                  let site = Location.Create(row.Site.SyntaxTree, row.Site.Span)
                  where !watched.Any(held => held.Site.Equals(site))
                  select Diagnostic.Create(Descriptors.s_scriptRunner, site, command.Type.Name);

            foreach (Diagnostic finding in watched.Select(static held => Diagnostic.Create(Descriptors.s_scriptInEventWatcher, held.Site, Label(held.Watcher))).Concat(commands))
                end.ReportDiagnostic(finding);
        }

        private bool Deferred(ISymbol member) => Among(member, _deferring);

        private bool Runner(INamedTypeSymbol command)
            => Bases(command).Select(held => Marked(held, Sdk.CommandStyle)).FirstOrDefault(static style => style is not null) is { ConstructorArguments: [{ Value: int styles }] }
            && Sdk.ScriptRunner is { ConstantValue: int runner } && (styles & runner) is not 0;
    }
}

public sealed class ScriptedMemberRule() : RuleSource(Descriptors.s_scriptedMember) {
    private static readonly char[] s_blanks = [' ', '\t', '\r', '\n'];

    private static readonly char[] s_prefixes = ['_', '-', '\'', '!'];

    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        RhinoSdk sdk = host.Table(static host => new RhinoSdk(host));
        return [
            new Rule.Call([.. sdk.Scripts, .. sdk.MenuScripts], (found, analysis) => {
                if (found is IInvocationOperation call
                    && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Type.SpecialType is SpecialType.System_String) is { Value: var script }
                    && Prefix(script) is { } text && Command(sdk.ScriptedCommands, text) is { } command)
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.s_scriptedMember, script.Syntax.GetLocation(), Label(call.TargetMethod), command,
                        string.Join(separator: "` or `", values: sdk.ScriptedCommands[command].Select(Label).Distinct(StringComparer.Ordinal))));
            }),
        ];
    }

    private static string? Prefix(IOperation script)
        => Stripped(script) switch {
            { ConstantValue: { HasValue: true, Value: string text } } => text,
            IInterpolatedStringOperation { Parts: [IInterpolatedStringTextOperation { Text.ConstantValue.Value: string text }, ..] } => text,
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Add, LeftOperand: var left } => Prefix(left),
            _ => null,
        };

    private static string? Command(ImmutableDictionary<string, ImmutableArray<ISymbol>> commands, string script) {
        ImmutableArray<string> words = [.. script.Split(s_blanks, StringSplitOptions.RemoveEmptyEntries).Select(static word => word.TrimStart(s_prefixes)).Where(static word => word.Length > 0)];
        return new[] { string.Join(separator: " ", values: words.Take(count: 2)), words.FirstOrDefault() }.FirstOrDefault(name => name is not null && commands.ContainsKey(name));
    }
}

public sealed class UnrecordedEditRule() : RuleSource(Descriptors.s_unrecordedEdit) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
        => host.Table(static host => new RhinoSdk(host)) is { Inputs.IsEmpty: false, ObjectEdits.IsEmpty: false } sdk
            ? [new Rule.Assembly(() => new Unrecorded(host.Table(static host => new CallGraph(host)), sdk))]
            : [];

    private sealed record Unrecorded(CallGraph Graph, RhinoSdk Sdk) : Ledger {
        internal override ImmutableArray<OperationKind> Kinds => CallGraph.s_kinds;

        internal override void See(IOperation found, OperationAnalysisContext analysis) => Graph.See(found, analysis);

        internal override void Close(CompilationAnalysisContext end) {
            foreach (Diagnostic finding in
                from root in Graph.Implementations(Sdk.Inputs).Select(static input => (Body: (ISymbol)input.Method, Shown: Label(input.Method)))
                    .Concat(from raised in Sdk.InputEvents from body in Graph.Given(taker => Same(taker, raised)) select (Body: body, Shown: Label(raised)))
                from row in Graph.Reached([root.Body], member => Among(member, Sdk.ObjectEdits), Recorded)
                select Diagnostic.Create(Descriptors.s_unrecordedEdit, Location.Create(row.Site.SyntaxTree, row.Site.Span), row.Site.GetSyntax(end.CancellationToken), root.Shown))
                end.ReportDiagnostic(finding);
        }

        private bool Recorded(ISymbol body)
            => Overridden(body).Any(held => Among(held, Sdk.RecordedInputs)) || Graph.Touches(body, member => Among(member, Sdk.UndoRecords));
    }
}

public sealed class ConstructedPlugInRule() : RuleSource(Descriptors.s_constructedPlugIn) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
        => host.Table(static host => new RhinoSdk(host)).PlugIn is { } plugIn
            ? [
                new Rule.Operation([OperationKind.ObjectCreation], (found, analysis) => {
                    if (found is IObjectCreationOperation { Type: { } made } && Derives(made, plugIn))
                        analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_constructedPlugIn, found.Syntax.GetLocation(), found.Syntax));
                }),
            ]
            : [];
}

public sealed class UnusableRegistrationRule() : RuleSource(Descriptors.s_unusableRegistration) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
        => host.Table(static host => new RhinoSdk(host)) is { Conduit: { } conduit, Document: { } document }
            ? [new Rule.Assembly(() => new Registered(host, conduit, document))]
            : [];

    private sealed record Registered(Host Host, INamedTypeSymbol Conduit, INamedTypeSymbol Document) : Ledger {
        private readonly ImmutableArray<ISymbol> _panels = Host.Members("O:Rhino.UI.Panels.RegisterPanel");

        private readonly ImmutableArray<ISymbol> _providers = Host.Members("M:Rhino.Render.CustomRenderMeshes.RenderMeshProvider.RegisterProvider(Rhino.Render.CustomRenderMeshes.RenderMeshProvider,Rhino.PlugIns.PlugIn)");

        private readonly ImmutableArray<ISymbol> _enabled = Host.Members("P:Rhino.Display.DisplayConduit.Enabled");

        private readonly ConcurrentBag<INamedTypeSymbol> _enabling = [];

        private readonly ConcurrentBag<(INamedTypeSymbol Conduit, SyntaxReference Site)> _made = [];

        internal override ImmutableArray<OperationKind> Kinds { get; } = [OperationKind.SimpleAssignment, OperationKind.ObjectCreation, OperationKind.Invocation];

        internal override void See(IOperation found, OperationAnalysisContext analysis) {
            switch (found) {
                case ISimpleAssignmentOperation { Target: IPropertyReferenceOperation { Property: var property, Instance.Type: INamedTypeSymbol receiver }, Value: var value }
                    when Among(property, _enabled) && value.ConstantValue is not { HasValue: true, Value: false }:
                    _enabling.Add(receiver);
                    break;
                case IObjectCreationOperation { Type: INamedTypeSymbol made } when Sourced(made) && Derives(made, Conduit):
                    _made.Add((made, found.Syntax.GetReference()));
                    break;
                case IInvocationOperation call when Among(call.TargetMethod, _panels)
                    && call.Arguments.Select(static argument => Stripped(argument.Value)).OfType<ITypeOfOperation>().FirstOrDefault() is { TypeOperand: INamedTypeSymbol panel } given
                    && !(Exposed(panel) && panel.InstanceConstructors.Any(made => made is { DeclaredAccessibility: Accessibility.Public } && made.Parameters switch {
                        [] => true,
                        [{ Type: var only }] => Same(only, Document) || only.SpecialType is SpecialType.System_UInt32,
                        _ => false,
                    })):
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.s_unusableRegistration, given.Syntax.GetLocation(), Label(call.TargetMethod), panel.Name,
                        "is not public with a public constructor taking a `RhinoDoc`, a `uint`, or nothing", "never opens it"));
                    break;
                case IInvocationOperation call when Among(call.TargetMethod, _providers) && Argument(call, 0) is { } given
                    && Stripped(given).Type is INamedTypeSymbol { IsAbstract: false } provider && Exposed(provider)
                    && provider.InstanceConstructors.Any(static made => made is { DeclaredAccessibility: Accessibility.Public, Parameters.IsEmpty: true }):
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.s_unusableRegistration, given.Syntax.GetLocation(), Label(call.TargetMethod), provider.Name,
                        "is public with a public parameterless constructor, which `RegisterProviders` registers as well", "holds it twice and throws when it disposes the second"));
                    break;
            }
        }

        internal override void Close(CompilationAnalysisContext end) {
            foreach ((INamedTypeSymbol conduit, SyntaxReference site) in _made.Where(row => !Bases(row.Conduit).Any(held => _enabling.Contains(held, SymbolEqualityComparer.Default))))
                end.ReportDiagnostic(Diagnostic.Create(
                    Descriptors.s_unusableRegistration, Location.Create(site.SyntaxTree, site.Span), site.GetSyntax(end.CancellationToken), conduit.Name,
                    "is never enabled", "never draws it"));
        }
    }
}
