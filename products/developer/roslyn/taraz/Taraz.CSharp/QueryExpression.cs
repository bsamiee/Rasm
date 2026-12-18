using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;

namespace Taraz.CSharp;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record SelectorCall(ExpressionSyntax Source, SyntaxToken Parameter, ExpressionSyntax Body) {
    internal IMethodSymbol? Bind(SemanticModel model, int position, string method)
        => model.GetSpeculativeSymbolInfo(
            position,
            SyntaxFactory.InvocationExpression(
                SyntaxFactory.MemberAccessExpression(
                    SyntaxKind.SimpleMemberAccessExpression, SyntaxFactory.ParenthesizedExpression(Source.WithoutTrivia()), SyntaxFactory.IdentifierName(method)),
                SyntaxFactory.ArgumentList(SyntaxFactory.SingletonSeparatedList(SyntaxFactory.Argument(
                    SyntaxFactory.SimpleLambdaExpression(SyntaxFactory.Parameter(Parameter.WithoutTrivia()), Body.WithoutTrivia()))))),
            SpeculativeBindingOption.BindAsExpression).Symbol as IMethodSymbol;

    internal Edit Replace(SemanticModel model, SyntaxNode target, IMethodSymbol method, ISymbol? parameter)
        => model.AnalyzeDataFlow(Body) is { Succeeded: true } flow && flow.DataFlowsIn.All(symbol => SymbolEqualityComparer.Default.Equals(symbol, parameter))
            && flow.UsedLocalFunctions.All(static function => function.IsStatic)
                ? Edits.Replace(target, $"{Source}.{method}(static {Parameter} => {Body})")
                : Edits.Replace(target, $"{Source}.{method}({Parameter} => {Body})");
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class QueryBindRule() : CompilationStartAnalyzer(Descriptors.QueryBind) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        IAssemblySymbol? effects = host.Table(static start => new LanguageExtSymbols(start)).Prelude?.ContainingAssembly;
        INamedTypeSymbol? enumerable = host.Type(typeof(Enumerable));
        return [
            new AnalyzerAction.Syntax([SyntaxKind.QueryExpression], (node, analysis)
                => node is QueryExpressionSyntax {
                    ContainsDirectives: false,
                    FromClause: { Type: null } first,
                    Body: { Clauses: [FromClauseSyntax { Type: null } second], Continuation: null,
                        SelectOrGroup: SelectClauseSyntax { Expression: IdentifierNameSyntax selected } },
                }
                    && analysis.SemanticModel is var model
                    && IsSame(model.GetSymbolInfo(selected, analysis.CancellationToken).Symbol, model.GetDeclaredSymbol(second, analysis.CancellationToken))
                    && model.GetOperation(node, analysis.CancellationToken)
                        is ITranslatedQueryOperation { Operation: IInvocationOperation { TargetMethod: var query, Type: { } result } } translated
                    && !IsCapturedAsSyntax(translated, host)
                    && (IsSame(query.ContainingAssembly, effects) ? "Bind" : IsSame(query.ContainingType, enumerable) ? nameof(Enumerable.SelectMany) : null) is { } name
                    && new SelectorCall(first.Expression, first.Identifier, second.Expression) is var call
                    && call.Bind(model, node.SpanStart, name) is { } method
                    && IsSame(query.ContainingAssembly, method.ContainingAssembly) && SymbolEqualityComparer.Default.Equals(method.ReturnType, result)
                        ? [
                            Descriptors.QueryBind.With(
                                node.GetLocation(), model,
                                [call.Replace(model, node.Parent as ParenthesizedExpressionSyntax ?? node, method, model.GetDeclaredSymbol(first, analysis.CancellationToken))],
                                analysis.CancellationToken, second, selected, first.Expression, name, first.Identifier.ValueText, second.Expression),
                        ]
                        : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class QueryKeywordNameRule() : CompilationStartAnalyzer(Descriptors.QueryKeywordName) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [new AnalyzerAction.NamedType(static type => type.ContainingType is null ? new KeywordNames() : null)];

    private sealed class KeywordNames : ScopeAnalyzer<ISymbol, SymbolAnalysisContext> {
        internal override ImmutableArray<OperationKind> Kinds => [OperationKind.TranslatedQuery];

        protected override IEnumerable<ISymbol> Facts(IOperation operation, OperationAnalysisContext analysis)
            => operation.SemanticModel is { } model
                ? operation.Syntax.DescendantNodes().OfType<IdentifierNameSyntax>()
                    .Where(static name => name.Parent is not NameColonSyntax
                        && SyntaxFacts.IsQueryContextualKeyword(SyntaxFacts.GetContextualKeywordKind(name.Identifier.ValueText)))
                    .Select(name => model.GetSymbolInfo(name, analysis.CancellationToken).Symbol).OfType<ISymbol>()
                    .Where(static symbol => symbol is ILocalSymbol or IRangeVariableSymbol
                        || (symbol is IParameterSymbol { ContainingSymbol: var member } && !OverriddenOrImplementedMembers(member).Skip(1).Any()))
                : [];

        protected override IEnumerable<Diagnostic> Find(ImmutableArray<ISymbol> facts, SymbolAnalysisContext end)
            => facts.Distinct(DeclarationComparer.s_shared).Select(static name => Diagnostic.Create(Descriptors.QueryKeywordName, name.Locations[0], name.Name));
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class FoldedSumRule() : CompilationStartAnalyzer(Descriptors.FoldedSum) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? enumerable = host.Type(typeof(Enumerable));
        ImmutableArray<ISymbol> folds = [
            .. host.Members($"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Aggregate)}").OfType<IMethodSymbol>()
                .Concat(host.Table(static start => new LanguageExtSymbols(start)).Methods("Fold"))
                .Where(static method => method.Parameters.Length == (method.IsExtensionMethod ? 3 : 2)),
        ];
        return [
            new AnalyzerAction.MemberReference(folds, (operation, analysis)
                => operation is IInvocationOperation { Syntax: InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax access }, SemanticModel: { } model } fold
                    && !IsCapturedAsSyntax(fold, host) && Receiver(fold)?.Syntax == access.Expression
                    && fold.Arguments.FirstOrDefault(static argument => Lambda(argument.Value) is not null) is {
                        Parameter.OriginalDefinition.Type: INamedTypeSymbol { DelegateInvokeMethod: { Parameters: [var left, var right], ReturnType: var state } },
                    } folder
                    && Lambda(folder.Value) is {
                        Symbol: {
                            Parameters: [var head, var tail],
                            ReturnType: { SpecialType: SpecialType.System_Int32 or SpecialType.System_Int64 or SpecialType.System_Double or SpecialType.System_Decimal } total,
                        },
                        Syntax: LambdaExpressionSyntax lambda,
                    } step
                    && (IsSame(left.Type, state), IsSame(right.Type, state)) switch {
                        (true, false) => (Total: head, Item: tail),
                        (false, true) => (Total: tail, Item: head),
                        _ => default,
                    } is ({ } accumulator, { } item)
                    && fold.Arguments.Any(argument => argument != folder && IsSame(argument.Parameter?.OriginalDefinition.Type, state) && argument.Value.ConstantValue.Value switch {
                        0 or 0L => true,
                        double seed => BitConverter.DoubleToInt64Bits(seed) is 0L,
                        decimal seed => decimal.GetBits(seed) is [0, 0, 0, 0],
                        _ => false,
                    })
                    && SingleOperation(step.Body) is IBinaryOperation {
                        OperatorKind: BinaryOperatorKind.Add, OperatorMethod: null or { ContainingType.SpecialType: SpecialType.System_Decimal },
                        LeftOperand: var leftTerm, RightOperand: var rightTerm, IsChecked: var isChecked, Type: var sum,
                    }
                    && IsSame(sum, total)
                    && total.SpecialType is SpecialType.System_Int32 or SpecialType.System_Int64 is var isInteger
                    && (isChecked || !isInteger)
                    && (IsSame(Variable(leftTerm), accumulator) ? rightTerm : isInteger && IsSame(Variable(rightTerm), accumulator) ? leftTerm : null)
                        is { Syntax: ExpressionSyntax body } term
                    && !term.DescendantsAndSelf().Any(part => IsSame(Variable(part), accumulator))
                    && (!body.Ancestors().TakeWhile(ancestor => ancestor != lambda).Any(static ancestor => ancestor is CheckedExpressionSyntax or CheckedStatementSyntax)
                        || !term.DescendantsAndSelf().Any(static part => part is IBinaryOperation or IUnaryOperation or IConversionOperation
                            or ICompoundAssignmentOperation or IIncrementOrDecrementOperation))
                    && item.DeclaringSyntaxReferences is [var reference] && reference.GetSyntax(analysis.CancellationToken) is ParameterSyntax parameter
                    && IsSame(model.GetTypeInfo(body, analysis.CancellationToken).Type, total)
                    && new SelectorCall(access.Expression, parameter.Identifier, body) is var call
                    && call.Bind(model, fold.Syntax.SpanStart, nameof(Enumerable.Sum)) is {
                        Parameters: [{ Type: INamedTypeSymbol { DelegateInvokeMethod.Parameters: [{ Type: var element }] } }], ReturnType: var result,
                    } method
                    && IsSame(method.ContainingType, enumerable) && IsSame(result, total) && SymbolEqualityComparer.Default.Equals(element, item.Type)
                        ? [
                            Descriptors.FoldedSum.With(
                                NameLocation(fold), model, [call.Replace(model, fold.Syntax, method, item)], analysis.CancellationToken, access, access.Expression, item.Name, body),
                        ]
                        : []),
        ];
    }
}
