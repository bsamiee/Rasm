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
            .. edits.SelectMany(static edit => edit switch {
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

    internal static ImmutableQueue<(T Item, TextSpan Span)> Place<T>(IEnumerable<(T Item, TextSpan Span, int Length)> items)
        => items.Aggregate((Shift: 0, Positions: ImmutableQueue<(T, TextSpan)>.Empty), static (state, item) => (
            state.Shift + item.Length - item.Span.Length, state.Positions.Enqueue((item.Item, new TextSpan(item.Span.Start + state.Shift, item.Length))))).Positions;

    internal static string Expand(string text, char marker, IEnumerable<string> values)
        => string.Concat(text.Split(marker).Zip(values.Append(""), static (literal, value) => literal + value));

    internal static TextChange Render(Edit edit, CancellationToken token)
        => new(edit.Target.SourceSpan, edit switch {
            Edit.Removal => "",
            Edit.Replacement { Operands.IsEmpty: true } replacement => replacement.Text,
            Edit.Replacement replacement => Expand(replacement.Text, Edit.Operand,
                replacement.Operands.Select(operand => operand.SourceTree!.GetText(token).ToString(operand.SourceSpan))),
        });

    internal static ImmutableArray<Edit> Substitute(ImmutableArray<Edit> edits, Func<Edit.Replacement, Location, Edit.Replacement> bind, CancellationToken token)
        => Compose(edits, edits.Where(edit => !IsCopied(edit, edits)), bind, token);

    internal static ImmutableArray<Edit> Merge(ImmutableArray<ImmutableArray<Edit>> groups, CancellationToken token) {
        token.ThrowIfCancellationRequested();
        ImmutableArray<Edit> requested = [.. groups.SelectMany(static group => group)];
        if (requested.All(static edit => edit is Edit.Replacement copy && copy.Operands.All(operand => Contains(copy.Target, operand))) && !HasOverlap(requested)) return requested;

        ImmutableList<ImmutableArray<Edit>> accepted = groups.Aggregate(ImmutableList<ImmutableArray<Edit>>.Empty, (prior, group)
            => token.IsCancellationRequested ? throw new OperationCanceledException(token)
                : prior.Any(other => Conflict(group, other, token)) ? prior : prior.Add(group));
        ImmutableArray<Edit> edits = CombineRemovals([.. accepted.SelectMany(static group => group)], token);
        return Compose(edits, Outermost(edits), static (replacement, _) => replacement, token);
    }

    private static ImmutableArray<Edit> Compose(
        ImmutableArray<Edit> edits, IEnumerable<Edit> roots, Func<Edit.Replacement, Location, Edit.Replacement> bind, CancellationToken token) {
        if (edits.Length < 2) return edits is [Edit.Replacement only] ? [bind(only, only.Target)] : edits;

        ILookup<SyntaxTree, Edit> byTree = edits.ToLookup(static edit => edit.Target.SourceTree!);

        Edit Resolve(Edit edit, Location destination, ImmutableHashSet<Location> active) {
            token.ThrowIfCancellationRequested();
            if (edit is not Edit.Replacement source) return edit;

            Edit.Replacement replacement = bind(source, destination);
            if (replacement.Operands.IsEmpty) return replacement;

            Edit.Replacement Splice(Location operand) {
                ImmutableArray<Edit> inside = [.. byTree[operand.SourceTree!].Where(inner => !active.Contains(inner.Target) && Contains(operand, inner.Target))];
                if (inside.IsEmpty) return new(operand, Edit.Operand.ToString(), [operand]);

                ImmutableArray<Edit> nested = [
                    .. Outermost(inside).Where(inner => !IsCopied(inner, inside)).OrderBy(static inner => inner.Target.SourceSpan)
                        .Select(inner => Resolve(inner, destination, active.Add(inner.Target))),
                ];
                ImmutableArray<(Location? Gap, Edit.Replacement? Part)> pieces = [
                    .. from index in Enumerable.Range(0, nested.Length + 1)
                       let start = index is 0 ? operand.SourceSpan.Start : nested[index - 1].Target.SourceSpan.End
                       let next = index < nested.Length ? nested[index] : null
                       let end = next?.Target.SourceSpan.Start ?? operand.SourceSpan.End
                       select (start < end ? Location.Create(operand.SourceTree!, TextSpan.FromBounds(start, end)) : null, next as Edit.Replacement),
                ];
                return Assemble(operand, string.Concat(pieces.Select(static piece => (piece.Gap is null ? "" : Edit.Operand.ToString()) + piece.Part?.Text)),
                    pieces.SelectMany(static piece => piece.Gap is null ? piece.Part?.Operands ?? [] : (piece.Part?.Operands ?? []).Insert(0, piece.Gap)),
                    [.. pieces.Select(static piece => piece.Part).OfType<Edit.Replacement>()]);
            }

            ImmutableArray<Edit.Replacement> copies = [.. replacement.Operands.Select(Splice)];
            string text = Expand(replacement.Text, Edit.Operand, copies.Select(static copy => copy.Text));
            return text.Length is 0 ? new Edit.Removal(edit.Target)
                : Assemble(edit.Target, text, copies.SelectMany(static copy => copy.Operands), copies.Insert(0, replacement));
        }

        return [.. roots.Select(edit => Resolve(edit, edit.Target, [edit.Target]))];
    }

    private static Edit.Replacement Assemble(Location target, string text, IEnumerable<Location> operands, ImmutableArray<Edit.Replacement> sources)
        => new(target, text, [.. operands]) {
            Members = [.. sources.SelectMany(static source => source.Members)],
            Rebound = [.. sources.SelectMany(static source => source.Rebound)],
        };

    private static IEnumerable<Edit> Outermost(ImmutableArray<Edit> edits)
        => edits.Where(edit => !edits.Any(other => other.Target != edit.Target && Contains(other.Target, edit.Target)));

    private static bool IsCopied(Edit inner, ImmutableArray<Edit> group)
        => group.OfType<Edit.Replacement>().Any(outer => !ReferenceEquals(outer, inner) && outer.Operands.Any(operand => Contains(operand, inner.Target)));

    // --- [OVERLAPS]

    internal static bool Contains(Location outer, Location inner)
        => outer.SourceTree == inner.SourceTree && (inner.SourceSpan.IsEmpty
            ? outer.SourceSpan.Start < inner.SourceSpan.Start && inner.SourceSpan.Start < outer.SourceSpan.End
            : outer.SourceSpan.Contains(inner.SourceSpan));

    internal static bool HasOverlap(ImmutableArray<Edit> edits)
        => edits.Length > 1 && edits.GroupBy(static edit => edit.Target.SourceTree).Any(static group => {
            ImmutableArray<Location> targets = [.. group.Select(static edit => edit.Target).OrderBy(static location => location.SourceSpan)];
            return targets.Zip(targets.Skip(1), Overlap).Any(static overlap => overlap);
        });

    private static bool Overlap(Location left, Location right)
        => left == right || Contains(left, right) || Contains(right, left) || (left.SourceTree == right.SourceTree && left.SourceSpan.OverlapsWith(right.SourceSpan));

    private static bool Conflict(ImmutableArray<Edit> left, ImmutableArray<Edit> right, CancellationToken token) {
        bool Carries(Edit outer, Edit inner, ImmutableArray<Edit> group)
            => Contains(outer.Target, inner.Target) && group.OfType<Edit.Replacement>().Any(copy => copy.Operands.Any(operand => Contains(operand, inner.Target)
                && (operand != inner.Target || (inner is Edit.Replacement && IsPrimaryExpression(Render(inner, token).NewText!)))));
        return left.Any(first => right.Any(second => Overlap(first.Target, second.Target) && first != second && !(first is Edit.Removal && second is Edit.Removal)
            && (first.Target == second.Target || !(Carries(first, second, left) || Carries(second, first, right)))));
    }

    private static ImmutableArray<Edit> CombineRemovals(ImmutableArray<Edit> edits, CancellationToken token)
        => [
            .. edits.OfType<Edit.Replacement>().Distinct(),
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

    private static bool IsPrimaryExpression(string text)
        => SyntaxFactory.ParseExpression(text + ".x") is MemberAccessExpressionSyntax { Expression.Span: var span } && span == new TextSpan(0, text.Length);
}
