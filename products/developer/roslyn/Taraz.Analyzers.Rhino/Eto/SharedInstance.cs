using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Analyzers.Rhino.RhinoCommon;

namespace Taraz.Analyzers.Rhino.Eto;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CachedInstanceRule() : CompilationStartAnalyzer(Descriptors.CachedInstance) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static held => new RhinoCommonSymbols(held));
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
                DataFlow flow = host.Flow(resource, analysis.GetControlFlowGraph(), analysis.CancellationToken);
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
                            : flow.ReachingDefinitions(row.Value).Select(static value => (value, true)))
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
                analysis.ReportDiagnostic(Descriptors.CachedInstance.With(
                    resource.Syntax.GetLocation(), model, edits, analysis.CancellationToken, resource.Syntax, Label(cached)));
            }
        }

        return [
            new AnalyzerAction.MemberReference([
                .. sdk.Disposals,
                .. uses,
            ], Find),
            new AnalyzerAction.Operation([OperationKind.Using, OperationKind.UsingDeclaration], Find),
        ];

        static IEnumerable<IOperation> Initializers(IVariableDeclarationGroupOperation declared)
            => from declaration in declared.Declarations
               from declarator in declaration.Declarators
               let initializer = declarator.Initializer ?? declaration.Initializer
               where initializer is not null
               select initializer.Value;
    }
}
