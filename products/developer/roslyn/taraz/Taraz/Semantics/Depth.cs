using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Text;

namespace Taraz;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Depth {
    internal const int Limit = 3;

    internal static int Of(SyntaxNode member) => Levels(member).Select(static opened => opened.Level).DefaultIfEmpty().Max();

    internal static IEnumerable<SyntaxNode> Past(SyntaxNode member, int limit = Limit)
        => Levels(member).Where(opened => opened.Level == limit + 1).Select(static opened => opened.Scope);

    private static IEnumerable<(SyntaxNode Scope, int Level)> Levels(SyntaxNode member) {
        ImmutableArray<(SyntaxNode Scope, ImmutableArray<SyntaxNode> Holders)> scopes = [
            .. member.DescendantNodesAndSelf().Where(static node => Calls(node) || Opens(node)).Select(static node => (node, Holders(node).ToImmutableArray())),
        ];
        ImmutableHashSet<SyntaxNode> branching = [
            .. scopes.Where(static row => !Calls(row.Scope)).SelectMany(static row => row.Holders.Take(1)).Where(Calls),
        ];
        bool Counts(SyntaxNode scope) => !Calls(scope) || branching.Contains(scope);
        return scopes.Where(row => Counts(row.Scope)).Select(row => (row.Scope, 1 + row.Holders.Count(Counts)));
    }

    private static IEnumerable<SyntaxNode> Holders(SyntaxNode scope)
        => Chain(scope, static held => held.Parent)
            .Where(held => held.Parent is { } owner && (Calls(owner) || Opens(owner)) && !Guards(owner, held, scope.Span)).Select(static held => held.Parent!);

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

    private static bool Guards(SyntaxNode scope, SyntaxNode part, TextSpan held)
        => scope switch {
            IfStatementSyntax choice => part == choice.Condition,
            ConditionalExpressionSyntax choice => part == choice.Condition,
            SwitchStatementSyntax => part is not SwitchSectionSyntax section || section.Labels.Any(label => label.Span.Contains(held)),
            SwitchExpressionSyntax => part is not SwitchExpressionArmSyntax arm || arm.WhenClause?.Span.Contains(held) is true,
            ForStatementSyntax loop => part == loop.Condition,
            CommonForEachStatementSyntax loop => part == loop.Expression,
            WhileStatementSyntax loop => part == loop.Condition,
            DoStatementSyntax loop => part == loop.Condition,
            _ => false,
        };
}
