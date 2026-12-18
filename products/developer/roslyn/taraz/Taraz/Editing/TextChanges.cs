using System.Collections.Immutable;
using System.Globalization;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Text;

namespace Taraz;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct Edit(Location Target, string Text, ImmutableArray<Location> Operands) {
    internal const char Operand = '\uFFFC';

    internal const char Type = '\uFFFB';

    internal ImmutableArray<ISymbol> Members { get; init; } = [];

    internal ImmutableArray<ITypeSymbol> Types { get; init; } = [];

    internal ImmutableArray<ISymbol> Rebound { get; init; } = [];

    public bool Equals(Edit other)
        => Target == other.Target && string.Equals(Text, other.Text, StringComparison.Ordinal) && Operands.SequenceEqual(other.Operands)
        && Members.SequenceEqual(other.Members, SymbolEqualityComparer.Default) && Types.SequenceEqual<ITypeSymbol>(other.Types, SymbolEqualityComparer.Default)
        && Rebound.SequenceEqual(other.Rebound, SymbolEqualityComparer.Default);

    public override int GetHashCode() => (Target, Text, Operands.Length).GetHashCode();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class TextChanges {

    // --- [DIAGNOSTICS]

    internal static ImmutableDictionary<string, string?> ToProperties(ImmutableArray<Edit> edits)
        => edits.Select(static (edit, index) => new KeyValuePair<string, string?>(Key(index), edit.Text)).ToImmutableDictionary(StringComparer.Ordinal);

    internal static ImmutableArray<Location> ToLocations(ImmutableArray<Edit> edits) => [.. edits.SelectMany(static edit => edit.Operands.Prepend(edit.Target))];

    private static string Key(int index) => nameof(Edit) + index.ToString(CultureInfo.InvariantCulture);

    internal static ImmutableArray<Edit> Read(Diagnostic diagnostic) {
        IReadOnlyList<Location> locations = diagnostic.AdditionalLocations;
        ImmutableArray<(string Text, int Width)> texts = [
            .. Enumerable.Range(0, diagnostic.Properties.Count).Select(index => diagnostic.Properties.TryGetValue(Key(index), out string? text) ? text : null)
                .TakeWhile(static text => text is not null).OfType<string>().Select(static text => (text, 1 + text.Count(static mark => mark is Edit.Operand))),
        ];
        return locations.Count == texts.Sum(static edit => edit.Width) && locations.All(static location => location.IsInSource)
            ? [
                .. texts.Select((edit, index) => (edit.Text, edit.Width, Start: texts.Take(index).Sum(static previous => previous.Width)))
                    .Select(edit => new Edit(locations[edit.Start], edit.Text, [.. locations.Skip(edit.Start + 1).Take(edit.Width - 1)])),
            ]
            : [];
    }

    // --- [COMPOSITION]

    internal static ImmutableArray<Edit> Merge(IEnumerable<ImmutableArray<Edit>> groups, CancellationToken token) {
        ImmutableArray<Edit>.Builder accepted = ImmutableArray.CreateBuilder<Edit>();
        foreach (ImmutableArray<Edit> group in groups) {
            token.ThrowIfCancellationRequested();
            if (!group.Any(edit => accepted.Any(other => Conflict(edit, group, other, accepted, token)))) accepted.AddRange(group);
        }

        return CombineRemovals(accepted.ToImmutable(), token);
    }

    internal static ImmutableArray<TextChange> ToTextChanges(SyntaxTree tree, ImmutableArray<Edit> edits, CancellationToken token) {
        ILookup<SyntaxTree, Edit> byTree = edits.ToLookup(static edit => edit.Target.SourceTree!);
        Dictionary<Location, string> rendered = [];
        HashSet<Location> active = [];
        string Render(Edit edit) {
            token.ThrowIfCancellationRequested();
            if (rendered.TryGetValue(edit.Target, out string? text)) return text;
            if (edit.Operands.IsEmpty) return edit.Text;

            active.Add(edit.Target);
            string[] literals = edit.Text.Split(Edit.Operand);
            string result = string.Concat(edit.Operands.Select((operand, index) => literals[index] + RenderOperand(operand)).Append(literals[^1]));
            active.Remove(edit.Target);
            return rendered[edit.Target] = result;
        }

        string RenderOperand(Location operand) {
            SourceText text = operand.SourceTree!.GetText(token);
            ImmutableArray<Edit> inside = [.. byTree[operand.SourceTree!].Where(edit => !active.Contains(edit.Target) && Contains(operand, edit.Target))];
            return inside.IsEmpty ? text.ToString(operand.SourceSpan)
                : text.GetSubText(operand.SourceSpan).WithChanges(Outermost(inside, operand.SourceSpan.Start)).ToString();
        }

        IEnumerable<TextChange> Outermost(ImmutableArray<Edit> nested, int offset)
            => from edit in nested
               where !nested.Any(outer => outer.Target != edit.Target && Contains(outer.Target, edit.Target))
               let span = edit.Target.SourceSpan
               orderby span.Start, span.Length
               select new TextChange(new TextSpan(span.Start - offset, span.Length), Render(edit));

        return [.. Outermost([.. byTree[tree]], 0)];
    }

    // --- [OVERLAPS]

    internal static bool Contains(Location outer, Location inner)
        => outer.SourceTree == inner.SourceTree && (inner.SourceSpan.IsEmpty
            ? outer.SourceSpan.Start < inner.SourceSpan.Start && inner.SourceSpan.Start < outer.SourceSpan.End
            : outer.SourceSpan.Contains(inner.SourceSpan));

    internal static bool Overlap(Location left, Location right)
        => left == right || Contains(left, right) || Contains(right, left) || (left.SourceTree == right.SourceTree && left.SourceSpan.OverlapsWith(right.SourceSpan));

    private static bool Conflict(Edit edit, ImmutableArray<Edit> group, Edit other, ImmutableArray<Edit>.Builder accepted, CancellationToken token)
        => Overlap(edit.Target, other.Target) && !(IsRemoval(edit) && IsRemoval(other))
            && (edit.Target == other.Target || (!(Contains(edit.Target, other.Target) && IsInsideOperand(other, group, token))
            && !(Contains(other.Target, edit.Target) && IsInsideOperand(edit, accepted, token))));

    private static bool IsRemoval(Edit edit) => edit is { Text: "", Operands.IsEmpty: true, Target.SourceTree: not null };

    private static ImmutableArray<Edit> CombineRemovals(ImmutableArray<Edit> edits, CancellationToken token)
        => [
            .. edits.Where(static edit => !IsRemoval(edit)),
            .. edits.Where(IsRemoval).GroupBy(static edit => edit.Target.SourceTree!).SelectMany(tree => CombineAdjacent(tree, token)),
        ];

    private static IEnumerable<Edit> CombineAdjacent(IGrouping<SyntaxTree, Edit> tree, CancellationToken token) {
        using IEnumerator<TextSpan> spans = tree.Select(static edit => edit.Target.SourceSpan).OrderBy(static span => span).GetEnumerator();
        if (!spans.MoveNext()) yield break;

        TextSpan run = spans.Current;
        TextSpan first = run;
        Edit RemoveRun() {
            if (first == run) return new(Location.Create(tree.Key, run), "", []);

            SyntaxNode root = tree.Key.GetRoot(token);
            SourceText text = tree.Key.GetText(token);
            int start = run.Start;
            int end = run.End;
            while (start < end && char.IsWhiteSpace(text[start])) start++;
            while (end > start && char.IsWhiteSpace(text[end - 1])) end--;
            TextSpan removal = end > start ? RemovalSpan(root.FindToken(start), root.FindToken(end - 1), token) : run;
            return new(Location.Create(tree.Key, removal.Contains(run) && !root.DescendantTrivia(removal).Any(trivia =>
                !run.Contains(trivia.Span) && trivia.Kind() is not (SyntaxKind.WhitespaceTrivia or SyntaxKind.EndOfLineTrivia)) ? removal : run), "", []);
        }

        while (spans.MoveNext()) {
            token.ThrowIfCancellationRequested();
            if (spans.Current.Start > run.End) {
                yield return RemoveRun();
                run = spans.Current;
                first = run;
            } else {
                run = TextSpan.FromBounds(run.Start, Math.Max(run.End, spans.Current.End));
            }
        }

        yield return RemoveRun();
    }

    // --- [REMOVALS]

    internal static TextSpan RemovalSpan(SyntaxToken first, SyntaxToken last, CancellationToken token) {
        SourceText text = first.SyntaxTree!.GetText(token);
        TextLineCollection lines = text.Lines;
        int CountLines(int from, int step, bool blank)
            => Enumerable.Range(1, lines.Count).Select(count => from + count * step)
                .TakeWhile(index => index >= 0 && index < lines.Count && (step > 0 || lines[index].Start >= first.FullSpan.Start) && string.IsNullOrWhiteSpace(lines[index].ToString()) == blank)
                .Count();
        int line = lines.IndexOf(first.SpanStart);
        int top = line - CountLines(line, -1, blank: false);
        int start = top == line ? first.SpanStart : lines[top].Start;
        int end = last.TrailingTrivia.Where(static trivia => trivia.Kind() is not (SyntaxKind.WhitespaceTrivia or SyntaxKind.EndOfLineTrivia))
            .Select(static trivia => trivia.Span.End).DefaultIfEmpty(last.Span.End).Last();
        int bottom = lines.IndexOf(end);
        string before = text.ToString(TextSpan.FromBounds(lines[top].Start, start));
        string after = text.ToString(TextSpan.FromBounds(end, lines[bottom].End));
        (int above, int below) = (CountLines(top, -1, blank: true), CountLines(bottom, 1, blank: true));
        return (string.IsNullOrWhiteSpace(before), string.IsNullOrWhiteSpace(after)) switch {
            (true, true) => TextSpan.FromBounds(
                lines[below > 0 || last.GetNextToken().Kind() is SyntaxKind.CloseBraceToken or SyntaxKind.CloseBracketToken or SyntaxKind.CloseParenToken or SyntaxKind.None
                    ? top - above
                    : top].Start,
                lines[above is 0 && first.GetPreviousToken().IsKind(SyntaxKind.OpenBraceToken) ? bottom + below : bottom].EndIncludingLineBreak),
            (false, true) => TextSpan.FromBounds(lines[top].Start + before.TrimEnd().Length, end),
            _ => TextSpan.FromBounds(start, lines[bottom].End - after.TrimStart().Length),
        };
    }

    private static bool IsInsideOperand(Edit inner, IEnumerable<Edit> group, CancellationToken token)
        => group.Any(outer => outer.Target != inner.Target && outer.Operands.Any(operand => Contains(operand, inner.Target)
            && (operand != inner.Target || IsPrimaryExpression(string.Concat(inner.Text.Split(Edit.Operand).Zip(
                inner.Operands.Select(location => location.SourceTree!.GetText(token).ToString(location.SourceSpan)).Append(""), static (literal, copy) => literal + copy))))));

    private static bool IsPrimaryExpression(string text)
        => SyntaxFactory.ParseExpression(text + ".x") is MemberAccessExpressionSyntax { Expression.Span: var span } && span == new TextSpan(0, text.Length);
}
