using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class CachedInstanceRule() : RuleSource(Descriptors.s_cachedInstance) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        RhinoSdk sdk = host.Table(static host => new RhinoSdk(host));
        EffectSdk effects = host.Table(static host => new EffectSdk(host));
        ImmutableArray<ISymbol> uses = [.. effects.Uses.Where(static use => use is IMethodSymbol { Parameters.Length: 1 })];

        IOperation? Lifted(IOperation held)
            => held switch {
                IInvocationOperation call when Among(call.TargetMethod, effects.Lifts) => Argument(call, 0),
                IAnonymousFunctionOperation function => Sole(function.Body),
                _ => null,
            };

        IEnumerable<IOperation> Disposed(IOperation found)
            => found switch {
                IInvocationOperation call when Among(call.TargetMethod, uses) => call.Arguments.Select(static argument => argument.Value),
                IInvocationOperation { Instance: { } receiver } => [receiver],
                IMethodReferenceOperation { Instance: { } receiver } => [receiver],
                IUsingOperation { Resources: IVariableDeclarationGroupOperation group } => Initialized(group),
                IUsingOperation { Resources: var resource } => [resource],
                IUsingDeclarationOperation { DeclarationGroup: var group } => Initialized(group),
                _ => [],
            };

        void Find(IOperation found, OperationAnalysisContext analysis) {
            if (found.SemanticModel is { } model)
                foreach (Diagnostic finding in
                    from disposed in Disposed(found)
                    from cached in host.Flow(disposed, analysis.GetControlFlowGraph(), analysis.CancellationToken).Origins(disposed, Lifted).Select(Target).Where(member => Among(member, sdk.SharedInstances)).OfType<ISymbol>().Take(count: 1)
                    select Descriptors.s_cachedInstance.With(
                        disposed.Syntax.GetLocation(), model, Unreleased(found, analysis.CancellationToken), analysis.CancellationToken, disposed.Syntax, Label(cached)))
                    analysis.ReportDiagnostic(finding);
        }

        return sdk.SharedInstances.IsEmpty ? [] : [
            new Rule.Call([.. host.Type(typeof(IDisposable))?.GetMembers(nameof(IDisposable.Dispose)) ?? [], .. uses], Find),
            new Rule.Operation([OperationKind.Using, OperationKind.UsingDeclaration], Find),
        ];
    }

    private static IEnumerable<IOperation> Initialized(IVariableDeclarationGroupOperation group)
        => group.Declarations.SelectMany(static declaration => declaration.Declarators).Select(static declarator => declarator.Initializer?.Value).OfType<IOperation>();

    private static ImmutableArray<Edit> Unreleased(IOperation found, CancellationToken token)
        => found switch {
            IUsingDeclarationOperation { Syntax: LocalDeclarationStatementSyntax { AwaitKeyword.RawKind: 0, Declaration: { Variables.Count: 1 } declaration } statement }
                => [Edits.Replace(statement, $"{declaration};")],
            IInvocationOperation { Parent: IExpressionStatementOperation { Parent: IBlockOperation, Syntax: ExpressionStatementSyntax statement } } => [Edits.Remove(statement, token)],
            _ => [],
        };
}

public sealed class BackgroundControlRule() : RuleSource(Descriptors.s_backgroundControl) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
        => host.Table(static host => new RhinoSdk(host)) is { Widget: not null, Backgrounds.IsEmpty: false } sdk
            ? [new Rule.Assembly(() => new Pooled(host.Table(static host => new CallGraph(host)), sdk))]
            : [];

    private sealed record Pooled(CallGraph Graph, RhinoSdk Sdk) : Ledger {
        internal override ImmutableArray<OperationKind> Kinds => CallGraph.s_kinds;

        internal override void See(IOperation found, OperationAnalysisContext analysis) => Graph.See(found, analysis);

        internal override void Close(CompilationAnalysisContext end) {
            foreach (Diagnostic finding in
                (from root in Sdk.Backgrounds.Select(pool => (Pool: pool, Bound: (Func<ISymbol, bool>)Sdk.Bound))
                     .Concat(Sdk.Watchers.Select(watcher => (Pool: watcher, Bound: (Func<ISymbol, bool>)(member => Sdk.Bound(member) || Among(member, Sdk.ObjectEdits)))))
                 from row in Graph.Reached(Graph.Given(taker => Same(taker, root.Pool)), root.Bound, member => Among(member, Sdk.Dispatchers))
                 select (row.Site, root.Pool))
                .GroupBy(static row => Location.Create(row.Site.SyntaxTree, row.Site.Span))
                .Select(touched => Diagnostic.Create(
                    Descriptors.s_backgroundControl, touched.Key, touched.First().Site.GetSyntax(end.CancellationToken), Label(touched.First().Pool))))
                end.ReportDiagnostic(finding);
        }
    }
}

public sealed class PlatformTwinRule() : RuleSource(Descriptors.s_platformTwin) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        INamedTypeSymbol? graphics = host.Type("T:Eto.Drawing.Graphics");
        INamedTypeSymbol? fonts = host.Type("T:Grasshopper2.Eto.Drawing.OsFonts");
        bool Drawn(IOperation found) => Consumer(found) is IArgumentOperation { Parent: IInvocationOperation { TargetMethod.ContainingType: var owner } } && Same(owner, graphics);
        ImmutableArray<(ISymbol Plain, ISymbol Twin, string Reason, Func<IOperation, bool> Applies)> twins = [
            .. from row in new[] {
                   (Plain: "F:Eto.Forms.Keys.Control", Twin: "M:Grasshopper2.Extensions.KeyboardExtensionMethods.HasCommand(Eto.Forms.Keys)", Reason: "tests Command on macOS and Control elsewhere"),
                   (Plain: "P:Eto.Drawing.Font.LineHeight", Twin: "M:Grasshopper2.Extensions.EtoFormsMenuExtensionMethods.ComputeLineHeight(Eto.Drawing.Font)",
                       Reason: "measures one line height on Windows and macOS"),
                   (Plain: "P:Eto.Drawing.SystemColors.WindowBackground", Twin: "P:Grasshopper2.Eto.Drawing.OsColours.WindowBackground", Reason: "holds one window color across operating systems"),
                   (Plain: "O:Rhino.DocObjects.Tables.ViewTable.Redraw", Twin: "M:Grasshopper2.Extensions.RhinoCommonExtensionMethods.RedrawAndReturnImmediately(Rhino.RhinoDoc)",
                       Reason: "posts the redraw to the UI thread and returns at once"),
               }
               from plain in host.Members(row.Plain)
               from twin in host.Members(row.Twin)
               select (plain, twin, row.Reason, Applies: (Func<IOperation, bool>)(static _ => true)),
            .. from plain in host.Type("T:Eto.Drawing.SystemFonts")?.GetMembers().OfType<IMethodSymbol>() ?? []
               from twin in fonts?.GetMembers(plain.Name).OfType<IMethodSymbol>().Take(count: 1) ?? []
               select ((ISymbol)plain, (ISymbol)twin, Reason: "measures text at one resolution across operating systems", Applies: (Func<IOperation, bool>)Drawn),
        ];
        return twins.IsEmpty ? [] : [
            new Rule.Call([.. twins.Select(static row => row.Plain)], (found, analysis) => {
                if (Target(found) is { } member && twins.FirstOrDefault(row => Same(row.Plain, member)) is { Twin: { } twin, Reason: var reason, Applies: { } applies } && applies(found))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_platformTwin, found.Syntax.GetLocation(), Label(member), Label(twin), reason));
            }),
        ];
    }
}
