using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Analyzers;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct Edit(Location Target, string Text, ImmutableArray<Location> Operands) {
    internal const char Operand = '\uFFFC';

    internal const char Type = '\uFFFB';

    internal ImmutableArray<ISymbol> Members { get; init; } = [];

    internal ImmutableArray<ITypeSymbol> Types { get; init; } = [];

    internal ImmutableArray<ISymbol> Rebound { get; init; } = [];
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Changes {
    private const char Next = '\u001E';

    // --- [DIAGNOSTICS]

    internal static ImmutableDictionary<string, string?> Stored(ImmutableArray<Edit> edits)
        => ImmutableDictionary<string, string?>.Empty.Add(nameof(Edit), string.Join(Next.ToString(), edits.Select(static edit => edit.Text)));

    internal static ImmutableArray<Location> Located(ImmutableArray<Edit> edits) => [.. edits.SelectMany(static edit => edit.Operands.Prepend(edit.Target))];

    internal static ImmutableArray<Edit> Read(Diagnostic diagnostic) {
        IReadOnlyList<Location> held = diagnostic.AdditionalLocations;
        Edit Placed(int at, string text) => new(held[at], text, [.. held.Skip(at + 1).Take(text.Count(static mark => mark is Edit.Operand))]);
        return diagnostic.Properties.TryGetValue(nameof(Edit), out string? stored) && stored is not null && held.All(static location => location.IsInSource)
            ? stored.Split(Next).Aggregate(ImmutableArray<Edit>.Empty, (read, text) => read.Add(Placed(read.Sum(static edit => edit.Operands.Length + 1), text)))
            : [];
    }

    // --- [COMPOSITION]

    internal static ImmutableArray<Edit> Joined(IEnumerable<Diagnostic> findings, CancellationToken token)
        => Merged(
            findings.OrderBy(static finding => finding.Location.SourceTree?.FilePath, StringComparer.Ordinal).ThenBy(static finding => finding.Location.SourceSpan)
                .Select(Read)
                .Aggregate(ImmutableArray<Edit>.Empty, (held, edits) => edits.Any(edit => held.Any(other => Clash(edit, edits, other, held, token))) ? held : held.AddRange(edits)),
            token);

    internal static ImmutableArray<TextChange> Composed(SyntaxTree tree, ImmutableArray<Edit> edits, CancellationToken token)
        => Outermost([.. edits.Where(edit => edit.Target.SourceTree == tree)], edits, token);

    private static ImmutableArray<TextChange> Outermost(ImmutableArray<Edit> held, ImmutableArray<Edit> edits, CancellationToken token)
        => [
            .. held.Where(edit => !held.Any(outer => outer.Target != edit.Target && Holds(outer.Target, edit.Target)))
                .OrderBy(static edit => edit.Target.SourceSpan)
                .Select(edit => new TextChange(edit.Target.SourceSpan, Applied(edit, edits, token))),
        ];

    private static string Applied(Edit edit, ImmutableArray<Edit> edits, CancellationToken token)
        => string.Concat(edit.Text.Split(Edit.Operand).Zip(
            edit.Operands.Select(operand => Copied(operand, edits.Remove(edit), token)).Append(""), static (text, operand) => text + operand));

    private static string Copied(Location operand, ImmutableArray<Edit> edits, CancellationToken token)
        => operand.SourceTree?.GetText(token) is { } text && text.WithChanges(Outermost([.. edits.Where(edit => Holds(operand, edit.Target))], edits, token)) is var changed
            ? changed.ToString(TextSpan.FromBounds(operand.SourceSpan.Start, operand.SourceSpan.End + changed.Length - text.Length))
            : "";

    // --- [OVERLAPS]

    internal static bool Holds(Location outer, Location inner)
        => outer.SourceTree == inner.SourceTree && (inner.SourceSpan.IsEmpty
            ? outer.SourceSpan.Start < inner.SourceSpan.Start && inner.SourceSpan.Start < outer.SourceSpan.End
            : outer.SourceSpan.Contains(inner.SourceSpan));

    internal static bool Meets(Location left, Location right)
        => left == right || Holds(left, right) || Holds(right, left) || (left.SourceTree == right.SourceTree && left.SourceSpan.OverlapsWith(right.SourceSpan));

    private static bool Clash(Edit edit, ImmutableArray<Edit> edits, Edit other, ImmutableArray<Edit> held, CancellationToken token)
        => Meets(edit.Target, other.Target) && !(Removal(edit) && Removal(other)) && !Nested(edit, held, token) && !Nested(other, edits, token);

    private static bool Removal(Edit edit) => edit is { Text: "", Operands.IsEmpty: true, Target.SourceTree: not null };

    private static ImmutableArray<Edit> Merged(ImmutableArray<Edit> edits, CancellationToken token)
        => [
            .. edits.Where(static edit => !Removal(edit)),
            .. edits.Where(Removal).GroupBy(static edit => edit.Target.SourceTree!)
                .SelectMany(tree => tree.OrderBy(static edit => edit.Target.SourceSpan.Start).Aggregate(ImmutableArray<TextSpan>.Empty, static (runs, edit)
                    => runs is [.., var last] && last.End >= edit.Target.SourceSpan.Start
                        ? runs.SetItem(runs.Length - 1, TextSpan.FromBounds(last.Start, Math.Max(last.End, edit.Target.SourceSpan.End)))
                        : runs.Add(edit.Target.SourceSpan))
                    .Select(run => new Edit(Location.Create(tree.Key, Joined(tree.Key, run, tree.Where(edit => run.Contains(edit.Target.SourceSpan)).Skip(1).Any(), token)), "", []))),
        ];

    private static TextSpan Joined(SyntaxTree tree, TextSpan run, bool several, CancellationToken token)
        => several && tree.GetText(token) is var text && tree.GetRoot(token) is var root
            && Enumerable.Range(run.Start, run.Length).Where(at => !char.IsWhiteSpace(text[at])).ToImmutableArray() is [var start, .., var end]
                ? Cleared(root.FindToken(start), root.FindToken(end), token)
                : run;

    // --- [REMOVALS]

    internal static TextSpan Cleared(SyntaxToken first, SyntaxToken last, CancellationToken token) {
        SourceText text = first.SyntaxTree!.GetText(token);
        TextLineCollection lines = text.Lines;
        int Run(int from, int step, bool blank)
            => Enumerable.Range(1, lines.Count).Select(count => from + count * step)
                .TakeWhile(at => at >= 0 && at < lines.Count && (step > 0 || lines[at].Start >= first.FullSpan.Start) && string.IsNullOrWhiteSpace(lines[at].ToString()) == blank).Count();
        int line = lines.IndexOf(first.SpanStart);
        int top = line - Run(line, -1, blank: false);
        int start = top == line ? first.SpanStart : lines[top].Start;
        int end = last.TrailingTrivia.Where(static trivia => trivia.Kind() is not (SyntaxKind.WhitespaceTrivia or SyntaxKind.EndOfLineTrivia)).Select(static trivia => trivia.Span.End).DefaultIfEmpty(last.Span.End).Last();
        int bottom = lines.IndexOf(end);
        string before = text.ToString(TextSpan.FromBounds(lines[top].Start, start));
        string after = text.ToString(TextSpan.FromBounds(end, lines[bottom].End));
        (int above, int below) = (Run(top, -1, blank: true), Run(bottom, 1, blank: true));
        return (string.IsNullOrWhiteSpace(before), string.IsNullOrWhiteSpace(after)) switch {
            (true, true) => TextSpan.FromBounds(
                lines[below > 0 || last.GetNextToken().Kind() is SyntaxKind.CloseBraceToken or SyntaxKind.CloseBracketToken or SyntaxKind.CloseParenToken or SyntaxKind.None ? top - above : top].Start,
                lines[above is 0 && first.GetPreviousToken().IsKind(SyntaxKind.OpenBraceToken) ? bottom + below : bottom].EndIncludingLineBreak),
            (false, true) => TextSpan.FromBounds(lines[top].Start + before.TrimEnd().Length, end),
            _ => TextSpan.FromBounds(start, lines[bottom].End - after.TrimStart().Length),
        };
    }

    private static bool Nested(Edit edit, ImmutableArray<Edit> edits, CancellationToken token)
        => edits.Any(outer => outer.Operands.Any(operand => Holds(operand, edit.Target) && (operand != edit.Target || Tight(Applied(edit, [], token)))));

    private static bool Tight(string text)
        => SyntaxFactory.ParseExpression(text + ".x") is MemberAccessExpressionSyntax { Expression.Span: var held } && held == new TextSpan(0, text.Length);
}
