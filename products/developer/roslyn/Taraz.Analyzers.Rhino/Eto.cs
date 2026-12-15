using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class CachedInstanceRule() : RuleSource(Descriptors.s_cachedInstance) {
    internal override IEnumerable<Rule> Rules(Host host) {
        RhinoSdk sdk = host.Table(static host => new RhinoSdk(host));
        EffectSdk effects = host.Table(static host => new EffectSdk(host));
        ImmutableArray<ISymbol> shared = [.. sdk.SharedInstances, .. host.Members("O:Grasshopper2.Eto.Drawing.StandardFonts.Serif")];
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
                    from cached in host.Flow(disposed, analysis.GetControlFlowGraph()).Origins(disposed, Lifted).Select(Target).Where(member => Among(member, shared)).OfType<ISymbol>().Take(count: 1)
                    select Descriptors.s_cachedInstance.With(
                        disposed.Syntax.GetLocation(), model, Unreleased(found, analysis.CancellationToken), analysis.CancellationToken, disposed.Syntax, Label(cached)))
                    analysis.ReportDiagnostic(finding);
        }

        return shared.IsEmpty ? [] : [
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
    internal override IEnumerable<Rule> Rules(Host host)
        => host.Table(static host => new RhinoSdk(host)) is { Widget: not null, Backgrounds.IsEmpty: false } sdk
            ? [new Rule.Assembly(() => new Pooled(host.Table(static host => new CallGraph(host)), sdk))]
            : [];

    private sealed record Pooled(CallGraph Graph, RhinoSdk Sdk) : Ledger {
        internal override ImmutableArray<OperationKind> Kinds => CallGraph.s_kinds;

        internal override void See(IOperation found, OperationAnalysisContext analysis) => Graph.See(found, analysis);

        internal override void Close(CompilationAnalysisContext end) {
            foreach (Diagnostic finding in
                (from pool in Sdk.Backgrounds
                 from row in Graph.Reached(Graph.Given(taker => Same(taker, pool)), Sdk.EtoMember, member => Among(member, Sdk.Dispatchers))
                 select (row.Site, Pool: pool))
                .GroupBy(static row => Location.Create(row.Site.SyntaxTree, row.Site.Span))
                .Select(touched => Diagnostic.Create(
                    Descriptors.s_backgroundControl, touched.Key, touched.First().Site.GetSyntax(end.CancellationToken), Label(touched.First().Pool))))
                end.ReportDiagnostic(finding);
        }
    }
}
