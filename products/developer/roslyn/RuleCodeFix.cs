using System.Collections.Immutable;
using System.Globalization;
using System.Reflection;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CodeActions;
using Microsoft.CodeAnalysis.CodeFixes;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Editing;
using Microsoft.CodeAnalysis.Formatting;
using Microsoft.CodeAnalysis.Simplification;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Analyzers.CodeFixes;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct Fix(DiagnosticDescriptor Rule, Func<Document, ImmutableArray<Diagnostic>, CancellationToken, Task<Document>> Change);

internal readonly record struct Rewrite(string Text, ImmutableArray<int> Groups, ImmutableArray<TextSpan> Written) {
    internal static Rewrite Plain(string text) => new(text, [], []);

    public static Rewrite operator +(Rewrite left, Rewrite right)
        => new(left.Text + right.Text, left.Groups.AddRange(right.Groups.Select(at => at + left.Text.Length)), left.Written.AddRange(right.Written.Select(span => new TextSpan(span.Start + left.Text.Length, span.Length))));

    internal Rewrite Grouped(bool loose) => loose ? new Rewrite("(", [0], []) + this + Plain(")") : this;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public abstract class RuleCodeFix : CodeFixProvider {
    private static readonly SyntaxAnnotation s_named = new();

    private readonly ImmutableDictionary<string, Fix> _fixes;

    private protected RuleCodeFix(Type descriptors, params Fix[] fixes) {
        _fixes = fixes.ToImmutableDictionary(static fix => fix.Rule.Id, StringComparer.Ordinal);
        FixableDiagnosticIds = [
            .. descriptors.GetFields(BindingFlags.Static | BindingFlags.NonPublic).Select(static field => field.GetValue(null)).OfType<DiagnosticDescriptor>()
                .Where(static rule => rule.CustomTags.Contains(RulePages.Fixed, StringComparer.Ordinal))
                .Concat(TemplateRows.s_rows.Select(static row => row.Rule)).Select(static rule => rule.Id).Distinct(StringComparer.Ordinal),
        ];
    }

    // --- [REGISTRATION]

    public sealed override ImmutableArray<string> FixableDiagnosticIds { get; }

    public sealed override FixAllProvider GetFixAllProvider()
        => FixAllProvider.Create((context, document, diagnostics) =>
            FixedAsync(document, context.CodeActionEquivalenceKey!, [.. diagnostics.Where(diagnostic => string.Equals(diagnostic.Id, context.CodeActionEquivalenceKey, StringComparison.Ordinal))], context.CancellationToken)!,
            [.. WellKnownFixAllProviders.BatchFixer.GetSupportedFixAllScopes()]);

    public sealed override Task RegisterCodeFixesAsync(CodeFixContext context) {
        foreach (Diagnostic diagnostic in context.Diagnostics.Where(held => _fixes.ContainsKey(held.Id) || held.Properties.ContainsKey(nameof(Edit))))
            context.RegisterCodeFix(CodeAction.Create(
                diagnostic.Descriptor.Title.ToString(CultureInfo.InvariantCulture), token => FixedAsync(context.Document, diagnostic.Id, [diagnostic], token), diagnostic.Id), diagnostic);
        return Task.CompletedTask;
    }

    private async Task<Document> FixedAsync(Document document, string id, ImmutableArray<Diagnostic> diagnostics, CancellationToken cancellation) {
        Document changed = await (_fixes.TryGetValue(id, out Fix fix) ? fix.Change(document, diagnostics, cancellation) : RewrittenAsync(document, diagnostics, cancellation)).ConfigureAwait(false);
        Document simplified = await Simplifier.ReduceAsync(changed, Simplifier.Annotation, cancellationToken: cancellation).ConfigureAwait(false);
        return await Formatter.FormatAsync(simplified, Formatter.Annotation, cancellationToken: cancellation).ConfigureAwait(false);
    }

    // --- [EDITS]

    private static async Task<Document> RewrittenAsync(Document document, ImmutableArray<Diagnostic> diagnostics, CancellationToken cancellation) {
        SourceText text = await document.GetTextAsync(cancellation).ConfigureAwait(false);
        SyntaxNode root = (await document.GetSyntaxRootAsync(cancellation).ConfigureAwait(false))!;
        Rewrite rewrite = Composed(root, text, new(0, text.Length), [.. diagnostics.SelectMany(static diagnostic => Edit.Read(diagnostic))]);
        Document replaced = document.WithText(SourceText.From(rewrite.Text, text.Encoding, text.ChecksumAlgorithm));
        SyntaxNode parsed = (await replaced.GetSyntaxRootAsync(cancellation).ConfigureAwait(false))!;
        ImmutableArray<SyntaxNode> written = [.. rewrite.Written.Select(span => (Span: span, Node: parsed.FindNode(span, getInnermostNodeForTie: true))).Where(static row => row.Span.Contains(row.Node.Span)).Select(static row => row.Node)];
        ImmutableArray<SyntaxNode> named = [
            .. written.SelectMany(static node => node.DescendantNodesAndSelf()).Where(static node => node is AliasQualifiedNameSyntax { Alias.Identifier.RawKind: (int)SyntaxKind.GlobalKeyword })
                .Select(static node => node.AncestorsAndSelf().TakeWhile(static held => held is AliasQualifiedNameSyntax or QualifiedNameSyntax or MemberAccessExpressionSyntax).Last()),
        ];
        ILookup<SyntaxNode, SyntaxAnnotation> marks = written.Select(static node => (Node: node, Mark: Formatter.Annotation))
            .Concat(named.Select(static node => (Node: node, Mark: s_named)))
            .Concat(named.SelectMany(static node => new[] { node, node.Parent as InvocationExpressionSyntax }).OfType<SyntaxNode>().Select(static node => (Node: node, Mark: Simplifier.Annotation)))
            .Concat(rewrite.Groups.Select(at => (Node: parsed.FindToken(at).Parent!, Mark: Simplifier.Annotation)))
            .Distinct().ToLookup(static row => row.Node, static row => row.Mark);
        Document annotated = replaced.WithSyntaxRoot(parsed.ReplaceNodes(marks.Select(static row => row.Key), (node, current) => current.WithAdditionalAnnotations(marks[node])));
        return await ImportAdder.AddImportsAsync(annotated, s_named, cancellationToken: cancellation).ConfigureAwait(false);
    }

    private static Rewrite Composed(SyntaxNode root, SourceText text, TextSpan span, ImmutableArray<Edit> edits) {
        ImmutableArray<Edit> inside = [.. edits.Where(edit => span.Contains(edit.Target))];
        (Rewrite done, int end) = inside.Where(edit => !inside.Any(outer => outer.Target != edit.Target && outer.Target.Contains(edit.Target))).OrderBy(static edit => edit.Target.Start)
            .Aggregate((Done: Rewrite.Plain(""), End: span.Start), (held, edit) => edit.Target.Start < held.End ? held
                : (held.Done + Rewrite.Plain(text.ToString(TextSpan.FromBounds(held.End, edit.Target.Start))) + Applied(root, text, edit, inside.Remove(edit)), edit.Target.End));
        return done + Rewrite.Plain(text.ToString(TextSpan.FromBounds(end, span.End)));
    }

    private static Rewrite Applied(SyntaxNode root, SourceText text, Edit edit, ImmutableArray<Edit> inner) {
        SyntaxNode target = root.FindNode(edit.Target, getInnermostNodeForTie: true);
        ImmutableArray<int> marks = [.. Enumerable.Range(0, edit.Text.Length).Where(at => edit.Text[at] is >= Edit.First and < Edit.Next)];
        ImmutableArray<(string Text, TextSpan? Operand)> pieces = [
            .. marks.Add(edit.Text.Length).Zip(marks.Insert(0, -1), static (end, start) => (Start: start + 1, End: end))
                .SelectMany(cut => new (string, TextSpan?)[] { (edit.Text[cut.Start..cut.End], null), ("", cut.End < edit.Text.Length ? edit.Spans[edit.Text[cut.End] - Edit.First] : null) })
                .Where(static piece => piece is not ("", null)),
        ];
        ImmutableArray<TextSpan> operands = [.. pieces.Select(static piece => piece.Operand).OfType<TextSpan>()];
        ILookup<(bool Before, int At), SyntaxTrivia> comments = target.DescendantTrivia()
            .Where(trivia => edit.Target.Contains(trivia.Span) && !operands.Any(operand => operand.Contains(trivia.Span)) && trivia.Kind() is SyntaxKind.SingleLineCommentTrivia or SyntaxKind.MultiLineCommentTrivia)
            .ToLookup(comment => operands.Where(operand => operand.Start >= comment.Span.End).Select(static operand => (true, operand.Start))
                    .Concat(operands.OrderByDescending(static operand => operand.End).Select(static operand => (false, operand.Start))).DefaultIfEmpty((false, -1)).First());
        Rewrite Beside(bool before, int at)
            => Rewrite.Plain(string.Concat(comments[(before, at)].Select(comment => (before ? "" : " ") + comment.ToString() + (comment.IsKind(SyntaxKind.SingleLineCommentTrivia) ? "\n" : before ? " " : ""))));
        Rewrite body = pieces.Select((piece, at) => piece.Operand is { } operand
                ? Beside(before: true, operand.Start)
                    + Composed(root, text, operand, inner).Grouped(root.FindNode(operand, getInnermostNodeForTie: true) is ExpressionSyntax held && Loose(held)
                        && !Enclosed(at is 0 ? "" : pieces[at - 1].Text, at == pieces.Length - 1 ? "" : pieces[at + 1].Text))
                    + Beside(before: false, operand.Start)
                : Rewrite.Plain(piece.Text))
            .Aggregate(Rewrite.Plain(""), static (left, right) => left + right);
        Rewrite whole = body.Grouped(target.Span == edit.Target && target is ExpressionSyntax { Parent: not (ArgumentSyntax or AttributeArgumentSyntax or ArrowExpressionClauseSyntax or LambdaExpressionSyntax or EqualsValueClauseSyntax or ReturnStatementSyntax) }
                && Loose(SyntaxFactory.ParseExpression(body.Text)))
            + Beside(before: false, -1);
        return whole with { Written = whole.Written.Add(new(0, whole.Text.Length)) };
    }

    private static bool Enclosed(string before, string after)
        => (before.TrimEnd() is "" or [.., '(' or ',' or '[' or ':'] || before.TrimEnd().EndsWith("=>", StringComparison.Ordinal)) && after.TrimStart() is "" or [')' or ',' or ']' or ';', ..];

    private static bool Loose(ExpressionSyntax expression)
        => expression is BinaryExpressionSyntax or AssignmentExpressionSyntax or ConditionalExpressionSyntax or CastExpressionSyntax or PrefixUnaryExpressionSyntax or AwaitExpressionSyntax or SwitchExpressionSyntax
            or WithExpressionSyntax or RangeExpressionSyntax or IsPatternExpressionSyntax or QueryExpressionSyntax or ThrowExpressionSyntax or LambdaExpressionSyntax;
}
