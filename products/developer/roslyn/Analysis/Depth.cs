using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;

namespace Taraz.Analyzers;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Depth {
    internal const int Limit = 3;

    internal static int Of(SyntaxNode member) => Opened(member, 0, guarding: false).Select(static opened => opened.Level).DefaultIfEmpty().Max();

    internal static IEnumerable<SyntaxNode> Past(SyntaxNode member)
        => Opened(member, 0, guarding: false).Where(static opened => opened.Level == Limit + 1).Select(static opened => opened.Scope);

    private static IEnumerable<(SyntaxNode Scope, int Level)> Opened(SyntaxNode region, int level, bool guarding)
        => from scope in region.DescendantNodesAndSelf(static node => !Scoped(node))
           where Scoped(scope)
           let opens = !guarding && Opens(scope)
           let inner = opens ? level + 1 : level
           from opened in Enumerable.Repeat((Scope: scope, Level: inner), opens ? 1 : 0)
               .Concat(scope.ChildNodes().SelectMany(part => Guards(scope, part) ? Opened(part, level, guarding: true) : Opened(part, inner, guarding: false)))
           select opened;

    private static bool Scoped(SyntaxNode node)
        => Loops(node) || Calls(node) || node is IfStatementSyntax or ConditionalExpressionSyntax or SwitchStatementSyntax or SwitchExpressionSyntax or WhenClauseSyntax;

    private static bool Loops(SyntaxNode node) => node is ForStatementSyntax or CommonForEachStatementSyntax or WhileStatementSyntax or DoStatementSyntax;

    private static bool Calls(SyntaxNode node) => node is AnonymousFunctionExpressionSyntax or LocalFunctionStatementSyntax;

    private static bool Opens(SyntaxNode scope)
        => scope switch {
            IfStatementSyntax => scope.Parent is not ElseClauseSyntax,
            ConditionalExpressionSyntax => scope.AncestorsAndSelf().TakeWhile(node => node == scope || node is ParenthesizedExpressionSyntax).Last() is var held
                && !(held.Parent is ConditionalExpressionSyntax outer && outer.WhenFalse == held),
            SwitchStatementSyntax choice => choice.Sections.Count > 1,
            SwitchExpressionSyntax choice => choice.Arms.Count > 1,
            _ => Loops(scope) || (Calls(scope) && scope.DescendantNodes(node => node == scope || !Calls(node)).Any(static node => !Calls(node) && Opens(node))),
        };

    private static bool Guards(SyntaxNode scope, SyntaxNode part)
        => scope switch {
            IfStatementSyntax choice => part == choice.Condition,
            ConditionalExpressionSyntax choice => part == choice.Condition,
            SwitchStatementSyntax choice => choice.Sections.Count > 1 && part is not SwitchSectionSyntax,
            SwitchExpressionSyntax choice => choice.Arms.Count > 1 && part is not SwitchExpressionArmSyntax,
            _ => scope is WhenClauseSyntax || (Loops(scope) && part is not StatementSyntax),
        };
}
