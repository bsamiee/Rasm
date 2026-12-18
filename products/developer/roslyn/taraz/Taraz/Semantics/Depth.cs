using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Text;

namespace Taraz;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Depth {
    internal const int Limit = 3;

    internal static int Of(SyntaxNode member) => Levels(member).Select(static scope => scope.Level).DefaultIfEmpty().Max();

    internal static IEnumerable<SyntaxNode> Past(SyntaxNode member, int limit = Limit) => Levels(member).Where(scope => scope.Level == limit + 1).Select(static scope => scope.Node);

    private static IEnumerable<(SyntaxNode Node, int Level)> Levels(SyntaxNode member) {
        ImmutableArray<(SyntaxNode Node, ImmutableArray<SyntaxNode> Enclosing)> scopes = [
            .. member.DescendantNodesAndSelf().Where(static node => IsFunction(node) || IsBranch(node)).Select(static node => (node, EnclosingScopes(node).ToImmutableArray())),
        ];
        ImmutableHashSet<SyntaxNode> branchingFunctions = [
            .. scopes.Where(static scope => !IsFunction(scope.Node)).SelectMany(static scope => scope.Enclosing.Take(1)).Where(IsFunction),
        ];
        bool IsLevel(SyntaxNode node) => !IsFunction(node) || branchingFunctions.Contains(node);
        return scopes.Where(scope => IsLevel(scope.Node)).Select(scope => (scope.Node, 1 + scope.Enclosing.Count(IsLevel)));
    }

    private static IEnumerable<SyntaxNode> EnclosingScopes(SyntaxNode scope)
        => Iterate(scope, static node => node.Parent)
            .Where(node => node.Parent is { } parent && (IsFunction(parent) || IsBranch(parent)) && !IsCondition(parent, node, scope.Span)).Select(static node => node.Parent!);

    private static bool IsFunction(SyntaxNode node) => node is AnonymousFunctionExpressionSyntax or LocalFunctionStatementSyntax;

    private static bool IsBranch(SyntaxNode node)
        => node switch {
            IfStatementSyntax => node.Parent is not ElseClauseSyntax,
            ConditionalExpressionSyntax => node.AncestorsAndSelf().TakeWhile(ancestor => ancestor == node || ancestor is ParenthesizedExpressionSyntax).Last() is var expression
                && !(expression.Parent is ConditionalExpressionSyntax outer && outer.WhenFalse == expression),
            SwitchStatementSyntax choice => choice.Sections.Count > 1,
            SwitchExpressionSyntax choice => choice.Arms.Count > 1,
            _ => node is ForStatementSyntax or CommonForEachStatementSyntax or WhileStatementSyntax or DoStatementSyntax,
        };

    private static bool IsCondition(SyntaxNode scope, SyntaxNode child, TextSpan nested)
        => scope switch {
            IfStatementSyntax choice => child == choice.Condition,
            ConditionalExpressionSyntax choice => child == choice.Condition,
            SwitchStatementSyntax => child is not SwitchSectionSyntax section || section.Labels.Any(label => label.Span.Contains(nested)),
            SwitchExpressionSyntax => child is not SwitchExpressionArmSyntax arm || arm.WhenClause?.Span.Contains(nested) is true,
            ForStatementSyntax loop => child == loop.Condition,
            CommonForEachStatementSyntax loop => child == loop.Expression,
            WhileStatementSyntax loop => child == loop.Condition,
            DoStatementSyntax loop => child == loop.Condition,
            _ => false,
        };
}
