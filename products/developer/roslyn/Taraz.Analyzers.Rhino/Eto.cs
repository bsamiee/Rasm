using System.Collections.Immutable;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class CachedInstanceRule() : RuleSource(Descriptors.s_cachedInstance) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        ImmutableArray<INamedTypeSymbol> caches = HostTypes.For(compilation).Caches;
        ImmutableArray<ISymbol> disposals = Declared(compilation, "M:System.IDisposable.Dispose");
        LanguageExtTypes languageExt = LanguageExtTypes.For(compilation);
        ImmutableArray<IMethodSymbol> uses = [.. Members(languageExt.Prelude, "use").Where(static method => method.Parameters.Length is 1)];
        ImmutableArray<IMethodSymbol> lifts = Members(languageExt.IOModule, "lift", "pure");
        ControlFlow flow = ControlFlow.For(compilation);
        bool Disposes(IMethodSymbol method) => disposals.Any(dispose => Implements(method, dispose));
        static IEnumerable<IOperation> Resources(IVariableDeclarationGroupOperation group)
            => group.Declarations.SelectMany(static declaration => declaration.Declarators)
                .Select(static declarator => declarator.Initializer?.Value).OfType<IOperation>();
        IEnumerable<IOperation> Disposed(IOperation operation)
            => operation switch {
                IInvocationOperation { Instance: { } receiver } call when Disposes(call.TargetMethod) => [receiver],
                IMethodReferenceOperation { Instance: { } receiver } group when Disposes(group.Method) => [receiver],
                IInvocationOperation call when Among(call.TargetMethod, uses) => [call.Arguments[0].Value],
                IUsingOperation { Resources: IVariableDeclarationGroupOperation group } => Resources(group),
                IUsingOperation scope => [scope.Resources],
                IUsingDeclarationOperation declared => Resources(declared.DeclarationGroup),
                _ => [],
            };
        static ImmutableArray<(Location Target, FormattableString Replacement)> Unreleased(IOperation operation)
            => (operation.Syntax, operation.Parent) switch {
                (LocalDeclarationStatementSyntax { AwaitKeyword.RawKind: 0, UsingKeyword: var keyword, Declaration: { Variables.Count: 1 } declaration }, _) => [Edit.Removed(keyword, declaration.GetFirstToken())],
                (InvocationExpressionSyntax, IExpressionStatementOperation { Parent: IBlockOperation, Syntax: ExpressionStatementSyntax statement }) => [Edit.Removed(statement.GetFirstToken(), statement.GetLastToken().GetNextToken())],
                _ => [],
            };
        IEnumerable<ISymbol> Cached(IOperation disposed, CancellationToken token)
            => ControlFlow.Trace<ControlFlow.Value, ISymbol>([ControlFlow.At(disposed)], current => current.Operation switch {
                var read when Target(read) is { } member && Among(member.ContainingType, caches) && disposals.Any(dispose => read.Type?.FindImplementationForInterfaceMember(dispose) is not null) => ([], [member]),
                IInvocationOperation call when Among(call.TargetMethod, lifts) => ([current.With(call.Arguments[0].Value)], []),
                IAnonymousFunctionOperation function when Sole(function.Body) is { } made => ([ControlFlow.At(made)], []),
                _ => (flow.Sources(current, token).Where(static source => source.HasValue).Select(static source => source.Value), []),
            }, depthFirst: false, token);
        return caches.IsEmpty || disposals.IsEmpty ? [] : [new Rule.Operations<IOperation>([OperationKind.Invocation, OperationKind.MethodReference, OperationKind.Using, OperationKind.UsingDeclaration], (operation, analysis) =>
            from disposed in Disposed(operation)
            from cached in Cached(disposed, analysis.CancellationToken).Take(1)
            select Edit.Report(Descriptors.s_cachedInstance, disposed.Syntax.GetLocation(), Unreleased(operation), disposed.Syntax, Label(cached)))];
    }
}
