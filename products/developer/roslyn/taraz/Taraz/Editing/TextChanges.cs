using System.Collections.Immutable;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Text;

namespace Taraz;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record Edit(Location Target) {
    internal const char Operand = '\uFFFC';

    internal const char Type = '\uFFFB';

    internal sealed record Removal(Location Target) : Edit(Target);

    internal sealed record Replacement(Location Target, string Text, ImmutableArray<Location> Operands) : Edit(Target) {
        internal ImmutableArray<ISymbol> Members { get; init; } = [];

        internal ImmutableArray<ITypeSymbol> Types { get; init; } = [];

        internal ImmutableArray<ISymbol> Rebound { get; init; } = [];

        public bool Equals([NotNullWhen(true)] Replacement? other)
            => other is not null && base.Equals(other) && string.Equals(Text, other.Text, StringComparison.Ordinal) && Operands.SequenceEqual(other.Operands)
            && Members.SequenceEqual(other.Members, SymbolEqualityComparer.Default) && Types.SequenceEqual<ITypeSymbol>(other.Types, SymbolEqualityComparer.Default)
            && Rebound.SequenceEqual(other.Rebound, SymbolEqualityComparer.Default);

        public override int GetHashCode() => (base.GetHashCode(), StringComparer.Ordinal.GetHashCode(Text), Operands.Length).GetHashCode();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class TextChanges {

    // --- [DIAGNOSTICS]

    internal static ImmutableDictionary<string, string?> ToProperties(ImmutableArray<Edit> edits)
        => edits.Select(static (edit, index) => new KeyValuePair<string, string?>(
            Key(index),
            edit switch {
                Edit.Removal => null,
                Edit.Replacement replacement => replacement.Text,
            })).ToImmutableDictionary(StringComparer.Ordinal);

    internal static ImmutableArray<Location> ToLocations(ImmutableArray<Edit> edits)
        => [
            .. edits.SelectMany<Edit, Location>(static edit => edit switch {
                Edit.Removal removal => [removal.Target],
                Edit.Replacement replacement => replacement.Operands.Prepend(replacement.Target),
            }),
        ];

    private static string Key(int index) => nameof(Edit) + index.ToString(CultureInfo.InvariantCulture);

    internal static ImmutableArray<Edit> Read(Diagnostic diagnostic) {
        IReadOnlyList<Location> locations = diagnostic.AdditionalLocations;
        ImmutableArray<(string? Text, int Width)> entries = [
            .. Enumerable.Range(0, diagnostic.Properties.Count)
                .Select(index => diagnostic.Properties.TryGetValue(Key(index), out string? text) ? (Found: true, Text: text) : default)
                .TakeWhile(static row => row.Found)
                .Select(static row => (row.Text, row.Text is null ? 1 : 1 + row.Text.Count(static mark => mark is Edit.Operand))),
        ];
        return locations.Count != entries.Sum(static entry => entry.Width) || !locations.All(static location => location.IsInSource)
            ? []
            : [
                .. entries.Aggregate((Start: 0, Edits: ImmutableList<Edit>.Empty), (state, entry) => (
                    state.Start + entry.Width,
                    state.Edits.Add(entry.Text is null
                        ? new Edit.Removal(locations[state.Start])
                        : new Edit.Replacement(locations[state.Start], entry.Text, [.. locations.Skip(state.Start + 1).Take(entry.Width - 1)])))).Edits,
            ];
    }

    // --- [COMPOSITION]

    internal static ImmutableArray<Edit> Merge(IEnumerable<ImmutableArray<Edit>> groups, CancellationToken token)
        => CombineRemovals(groups.Aggregate(ImmutableList<Edit>.Empty, (accepted, group) => token.IsCancellationRequested ? throw new OperationCanceledException(token)
            : group.Any(edit => accepted.Any(other => Conflict(edit, group, other, accepted, token))) ? accepted
            : accepted.AddRange(group)), token);

    internal static ImmutableArray<TextChange> ToTextChanges(SyntaxTree tree, ImmutableArray<Edit> edits, CancellationToken token)
        => ToTextChanges(edits, [tree], token).Single().Changes;

    internal static IEnumerable<(SyntaxTree Tree, ImmutableArray<TextChange> Changes)> ToTextChanges(ImmutableArray<Edit> edits, CancellationToken token)
        => ToTextChanges(edits, trees: null, token);

    private static IEnumerable<(SyntaxTree Tree, ImmutableArray<TextChange> Changes)> ToTextChanges(
        ImmutableArray<Edit> edits, IEnumerable<SyntaxTree>? trees, CancellationToken token) {
        ILookup<SyntaxTree, Edit> byTree = edits.ToLookup(static edit => edit.Target.SourceTree!);
        Dictionary<Location, string> rendered = [];
        HashSet<Location> active = [];
        string Render(Edit edit)
            => edit switch {
                Edit.Removal => "",
                Edit.Replacement { Operands.IsEmpty: true } replacement => replacement.Text,
                Edit.Replacement replacement => RenderReplacement(replacement),
            };

        string RenderReplacement(Edit.Replacement edit) {
            token.ThrowIfCancellationRequested();
            if (rendered.TryGetValue(edit.Target, out string? text)) return text;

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

        return (trees ?? byTree.Select(static group => group.Key)).Select(tree => (Tree: tree, Changes: Outermost([.. byTree[tree]], 0).ToImmutableArray()));
    }

    // --- [OVERLAPS]

    internal static bool Contains(Location outer, Location inner)
        => outer.SourceTree == inner.SourceTree && (inner.SourceSpan.IsEmpty
            ? outer.SourceSpan.Start < inner.SourceSpan.Start && inner.SourceSpan.Start < outer.SourceSpan.End
            : outer.SourceSpan.Contains(inner.SourceSpan));

    internal static bool Overlap(Location left, Location right)
        => left == right || Contains(left, right) || Contains(right, left) || (left.SourceTree == right.SourceTree && left.SourceSpan.OverlapsWith(right.SourceSpan));

    private static bool Conflict(Edit edit, ImmutableArray<Edit> group, Edit other, ImmutableList<Edit> accepted, CancellationToken token)
        => Overlap(edit.Target, other.Target) && !(edit is Edit.Removal && other is Edit.Removal)
            && (edit.Target == other.Target || (!(Contains(edit.Target, other.Target) && IsInsideOperand(other, group, token))
            && !(Contains(other.Target, edit.Target) && IsInsideOperand(edit, accepted, token))));

    private static ImmutableArray<Edit> CombineRemovals(ImmutableList<Edit> edits, CancellationToken token)
        => [
            .. edits.OfType<Edit.Replacement>(),
            .. edits.OfType<Edit.Removal>().GroupBy(static edit => edit.Target.SourceTree!).SelectMany(tree => CombineAdjacent(tree, token)),
        ];

    private static IEnumerable<Edit.Removal> CombineAdjacent(IGrouping<SyntaxTree, Edit.Removal> tree, CancellationToken token)
        => tree.Select(static edit => edit.Target.SourceSpan).OrderBy(static span => span)
            .Aggregate(ImmutableStack<(TextSpan First, TextSpan Run)>.Empty, static (runs, span)
                => !runs.IsEmpty && runs.Peek() is var last && span.Start <= last.Run.End
                    ? runs.Pop().Push((last.First, TextSpan.FromBounds(last.Run.Start, Math.Max(last.Run.End, span.End))))
                    : runs.Push((span, span)))
            .Select(row => new Edit.Removal(Location.Create(tree.Key, row.First == row.Run ? row.Run : RemovalSpan(tree.Key, row.Run, token))));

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

    private static TextSpan RemovalSpan(SyntaxTree tree, TextSpan run, CancellationToken token) {
        SyntaxNode root = tree.GetRoot(token);
        string removed = tree.GetText(token).ToString(run);
        int start = run.Start + removed.Length - removed.TrimStart().Length;
        int end = run.Start + removed.TrimEnd().Length;
        TextSpan removal = end > start ? RemovalSpan(root.FindToken(start), root.FindToken(end - 1), token) : run;
        return removal.Contains(run)
            && !root.DescendantTrivia(removal).Any(trivia => !run.Contains(trivia.Span) && trivia.Kind() is not (SyntaxKind.WhitespaceTrivia or SyntaxKind.EndOfLineTrivia))
            ? removal
            : run;
    }

    private static bool IsInsideOperand(Edit inner, IEnumerable<Edit> group, CancellationToken token)
        => group.OfType<Edit.Replacement>().Any(outer => outer.Target != inner.Target && outer.Operands.Any(operand => Contains(operand, inner.Target)
            && (operand != inner.Target || (inner is Edit.Replacement replacement && IsPrimaryExpression(string.Concat(replacement.Text.Split(Edit.Operand).Zip(
                replacement.Operands.Select(location => location.SourceTree!.GetText(token).ToString(location.SourceSpan)).Append(""), static (literal, copy) => literal + copy)))))));

    private static bool IsPrimaryExpression(string text)
        => SyntaxFactory.ParseExpression(text + ".x") is MemberAccessExpressionSyntax { Expression.Span: var span } && span == new TextSpan(0, text.Length);
}
