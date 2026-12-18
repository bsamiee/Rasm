using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.LanguageExt;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class QuadraticTraversalRule() : CompilationStartAnalyzer(Descriptors.QuadraticTraversal) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        return package.IO is null ? [] : [new AnalyzerAction.MemberReference([.. package.Methods("TraverseM")], (found, analysis) => {
            if (found is IInvocationOperation call && Receiver(call) is { } items && Same(items.Type, package.Seq)
                && (Same(call.Type, package.IO) || (call.Type is INamedTypeSymbol { TypeArguments: [var effect, _] } result
                    && Same(result, package.Kind) && Same(effect, package.IOModule))))
                analysis.ReportDiagnostic(Diagnostic.Create(
                    Descriptors.QuadraticTraversal, Named(call), call.Syntax is InvocationExpressionSyntax { Expression: var called } ? called : call.Syntax));
        })];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SeqSpreadRule() : CompilationStartAnalyzer(Descriptors.SeqSpread) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        static bool Stepped(IOperation operation, ISymbol held)
            => Ancestor<IOperation>(operation, static step => step is IAnonymousFunctionOperation { Symbol.Parameters.Length: > 1 } or ILoopOperation) switch {
                IAnonymousFunctionOperation { Symbol: { Parameters: var parameters } folder } =>
                    Same(parameters[0], held) && SymbolEqualityComparer.Default.Equals(parameters[0].Type, folder.ReturnType),
                ILoopOperation => held is ILocalSymbol,
                _ => false,
            };
        return package.Seq is not { } seq ? [] : [new AnalyzerAction.Operation([OperationKind.CollectionExpression], (operation, analysis) => {
            if (operation is ICollectionExpressionOperation { SemanticModel: { } model } collection && Same(collection.Type, seq)
                && collection.Elements.OfType<ISpreadOperation>().ToImmutableArray() is [{ Operand: var spread } copied]
                && collection.Elements.Remove(copied) is { IsEmpty: false } added
                && (collection.Elements[0] == copied || collection.Elements[^1] == copied)
                && SymbolEqualityComparer.Default.Equals(spread.Type, collection.Type) && Variable(Stripped(spread)) is { } held && Stepped(collection, held)
                && !Quoted(collection, host)
                && (held is IParameterSymbol || (Consumer(collection) is ISimpleAssignmentOperation { Target: ILocalReferenceOperation target } && Same(target.Local, held))))
                analysis.ReportDiagnostic(Descriptors.SeqSpread.With(
                    collection.Syntax.GetLocation(), model,
                    (collection.Elements[0] == copied, package.Add, package.Cons, added) switch {
                        (true, { } grown, _, _) => [Edits.Replace(collection.Syntax, $"{spread}.{grown}({added:).Add(})")],
                        (false, _, { } prepended, [var item]) => [Edits.Replace(collection.Syntax, $"{item}.{prepended}({spread})")],
                        _ => [],
                    },
                    analysis.CancellationToken, collection.Syntax, held.Name, added[0].Syntax));
        })];
    }
}
