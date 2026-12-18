using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;

namespace Taraz;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Depth {
    internal const int Limit = 3;

    internal static int Of(SyntaxNode member) => Measure(member).Max;

    private static (int Max, bool HasBranch) Measure(SyntaxNode node)
        => node switch {
            AnonymousFunctionExpressionSyntax or LocalFunctionStatementSyntax => Combine(node.ChildNodes()) switch {
                var (max, hasBranch) => (hasBranch ? max + 1 : max, false),
            },
            IfStatementSyntax choice when choice.Parent is not ElseClauseSyntax => Branch(
                Measure(choice.Condition).Max,
                choice.Else is { } otherwise ? Math.Max(Measure(choice.Statement).Max, Measure(otherwise).Max) : Measure(choice.Statement).Max),
            ConditionalExpressionSyntax choice when !IsChainedConditional(choice) => Branch(
                Measure(choice.Condition).Max,
                Math.Max(Measure(choice.WhenTrue).Max, Measure(choice.WhenFalse).Max)),
            SwitchStatementSyntax { Sections.Count: > 1 } choice => Branch(
                Math.Max(Measure(choice.Expression).Max, Combine(choice.Sections.SelectMany(static section => section.Labels)).Max),
                Combine(choice.Sections.SelectMany(static section => section.Statements)).Max),
            SwitchExpressionSyntax { Arms.Count: > 1 } choice => Branch(
                Math.Max(Measure(choice.GoverningExpression).Max, Combine(choice.Arms.Select(static arm => arm.WhenClause).OfType<SyntaxNode>()).Max),
                Combine(choice.Arms.Select(static arm => arm.Expression)).Max),
            ForStatementSyntax loop => Branch(
                Math.Max(
                    Math.Max(loop.Declaration is { } declaration ? Measure(declaration).Max : 0, loop.Condition is { } condition ? Measure(condition).Max : 0),
                    Combine(loop.Initializers).Max),
                Math.Max(Combine(loop.Incrementors).Max, Measure(loop.Statement).Max)),
            CommonForEachStatementSyntax loop => Branch(Measure(loop.Expression).Max, Measure(loop.Statement).Max),
            WhileStatementSyntax loop => Branch(Measure(loop.Condition).Max, Measure(loop.Statement).Max),
            DoStatementSyntax loop => Branch(Measure(loop.Condition).Max, Measure(loop.Statement).Max),
            _ => Combine(node.ChildNodes()),
        };

    private static (int Max, bool HasBranch) Branch(int conditionMax, int bodyMax) => (Math.Max(conditionMax, bodyMax + 1), true);

    private static (int Max, bool HasBranch) Combine(IEnumerable<SyntaxNode> nodes)
        => nodes.Aggregate((Max: 0, HasBranch: false), static (total, node) => Measure(node) switch {
            var (max, hasBranch) => (Math.Max(total.Max, max), total.HasBranch || hasBranch),
        });

    private static bool IsChainedConditional(ConditionalExpressionSyntax node)
        => Iterate<SyntaxNode>(node, static current => current.Parent is ParenthesizedExpressionSyntax parent ? parent : null).Last() is var expression
        && expression.Parent is ConditionalExpressionSyntax outer && outer.WhenFalse == expression;
}
