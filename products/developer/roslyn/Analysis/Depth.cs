using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;

namespace Taraz.Analyzers;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Depth {
    internal const int Limit = 3;

    internal static int Of(SyntaxNode member) => Levels(member).Select(static opened => opened.Level).DefaultIfEmpty().Max();

    internal static IEnumerable<SyntaxNode> Past(SyntaxNode member)
        => Levels(member).Where(static opened => opened.Level == Limit + 1).Select(static opened => opened.Scope);

    private static IEnumerable<(SyntaxNode Scope, int Level)> Levels(SyntaxNode member) {
        List<(SyntaxNode Scope, int Parent)> scopes = [];
        HashSet<int> branching = [];
        Stack<int> parents = new();
        foreach (SyntaxNode node in member.DescendantNodesAndSelf(static node => !Guards(node.Parent, node))
            .Where(static node => (Calls(node) || Opens(node)) && !Guards(node.Parent, node))) {
            while (parents.Count > 0 && !scopes[parents.Peek()].Scope.Span.Contains(node.Span)) parents.Pop();
            int parent = parents.Count is 0 ? -1 : parents.Peek();
            if (parent >= 0 && Calls(scopes[parent].Scope) && !Calls(node)) branching.Add(parent);
            parents.Push(scopes.Count);
            scopes.Add((node, parent));
        }

        int[] levels = new int[scopes.Count];
        for (int index = 0; index < scopes.Count; index++) {
            (SyntaxNode scope, int parent) = scopes[index];
            int level = parent < 0 ? 0 : levels[parent];
            bool opens = !Calls(scope) || branching.Contains(index);
            levels[index] = opens ? level + 1 : level;
            if (opens) yield return (scope, levels[index]);
        }
    }

    private static bool Loops(SyntaxNode node) => node is ForStatementSyntax or CommonForEachStatementSyntax or WhileStatementSyntax or DoStatementSyntax;

    private static bool Calls(SyntaxNode node) => node is AnonymousFunctionExpressionSyntax or LocalFunctionStatementSyntax;

    private static bool Opens(SyntaxNode scope)
        => scope switch {
            IfStatementSyntax => scope.Parent is not ElseClauseSyntax,
            ConditionalExpressionSyntax => scope.AncestorsAndSelf().TakeWhile(node => node == scope || node is ParenthesizedExpressionSyntax).Last() is var held
                && !(held.Parent is ConditionalExpressionSyntax outer && outer.WhenFalse == held),
            SwitchStatementSyntax choice => choice.Sections.Count > 1,
            SwitchExpressionSyntax choice => choice.Arms.Count > 1,
            _ => Loops(scope),
        };

    private static bool Guards(SyntaxNode? scope, SyntaxNode part)
        => scope switch {
            IfStatementSyntax choice => part == choice.Condition,
            ConditionalExpressionSyntax choice => part == choice.Condition,
            SwitchStatementSyntax choice => choice.Sections.Count > 1 && part is not SwitchSectionSyntax,
            SwitchExpressionSyntax choice => choice.Arms.Count > 1 && part is not SwitchExpressionArmSyntax,
            ForStatementSyntax loop => part == loop.Condition,
            CommonForEachStatementSyntax loop => part == loop.Expression,
            WhileStatementSyntax loop => part == loop.Condition,
            DoStatementSyntax loop => part == loop.Condition,
            _ => scope is WhenClauseSyntax,
        };
}
