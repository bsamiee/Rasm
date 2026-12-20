using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;

namespace Taraz;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Depth {
    internal const int Limit = 3;

    internal static int Of(SyntaxNode member) => Measure(member).Max;

    private static (int Max, bool Branch) Measure(SyntaxNode node) {
        static (int Max, bool Branch) Children(IEnumerable<SyntaxNode?> nodes)
            => nodes.OfType<SyntaxNode>().Select(Measure)
                .Aggregate((Max: 0, Branch: false), static (total, child) => (Math.Max(total.Max, child.Max), total.Branch || child.Branch));
        static (int Max, bool Branch) Choice(IEnumerable<SyntaxNode?> conditions, IEnumerable<SyntaxNode?> bodies)
            => (Math.Max(Children(conditions).Max, Children(bodies).Max + 1), true);

        return node switch {
            AnonymousFunctionExpressionSyntax or LocalFunctionStatementSyntax when Children(node.ChildNodes()) is var nested => (nested.Branch ? nested.Max + 1 : nested.Max, false),
            IfStatementSyntax { Parent: not ElseClauseSyntax } branch => Choice([branch.Condition], [branch.Statement, branch.Else]),
            ConditionalExpressionSyntax branch when !IsChainedConditional(branch) => Choice([branch.Condition], [branch.WhenTrue, branch.WhenFalse]),
            SwitchStatementSyntax { Sections.Count: > 1 } branch => Choice([branch.Expression, .. branch.Sections.SelectMany(static section => section.Labels)],
                branch.Sections.SelectMany(static section => section.Statements)),
            SwitchExpressionSyntax { Arms.Count: > 1 } branch => Choice([branch.GoverningExpression, .. branch.Arms.Select(static arm => arm.WhenClause)],
                branch.Arms.Select(static arm => arm.Expression)),
            ForStatementSyntax loop => Choice([loop.Declaration, loop.Condition, .. loop.Initializers], [loop.Statement, .. loop.Incrementors]),
            CommonForEachStatementSyntax loop => Choice([loop.Expression], [loop.Statement]),
            WhileStatementSyntax loop => Choice([loop.Condition], [loop.Statement]),
            DoStatementSyntax loop => Choice([loop.Condition], [loop.Statement]),
            _ => Children(node.ChildNodes()),
        };
    }

    private static bool IsChainedConditional(ConditionalExpressionSyntax node)
        => Iterate<SyntaxNode>(node, static current => current.Parent is ParenthesizedExpressionSyntax parent ? parent : null).Last() is var expression
        && expression.Parent is ConditionalExpressionSyntax outer && outer.WhenFalse == expression;
}
