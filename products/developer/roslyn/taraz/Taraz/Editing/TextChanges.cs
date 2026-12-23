using System.Collections.Immutable;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Text;

namespace Taraz;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record Edit(Location Target) {
    internal sealed record Removal(Location Target) : Edit(Target);

    internal sealed record Replacement(Location Target, string Text, ImmutableArray<Location> Operands) : Edit(Target) {
        internal ImmutableArray<ISymbol> Members { get; init; } = [];

        internal ImmutableArray<ITypeSymbol> Types { get; init; } = [];

        internal IMethodSymbol? Conversion { get; init; }

        public bool Equals([NotNullWhen(true)] Replacement? other)
            => other is not null && base.Equals(other) && string.Equals(Text, other.Text, StringComparison.Ordinal) && Operands.SequenceEqual(other.Operands)
            && Members.SequenceEqual(other.Members, SymbolEqualityComparer.Default) && Types.SequenceEqual<ITypeSymbol>(other.Types, SymbolEqualityComparer.Default)
            && SymbolEqualityComparer.Default.Equals(Conversion, other.Conversion);

        public override int GetHashCode() => (base.GetHashCode(), StringComparer.Ordinal.GetHashCode(Text), Operands.Length).GetHashCode();
    }

    internal const char Operand = '\uFFFC';

    internal const char Type = '\uFFFB';
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class TextChanges {
    private const char Escape = '\uFFFD';

    private static readonly char[] s_reserved = [Escape, Edit.Operand, Edit.Type];

    // --- [DIAGNOSTICS]

    internal static (ImmutableArray<Location> Locations, ImmutableDictionary<string, string?> Properties) Encode(ImmutableArray<Edit> edits)
        => ([.. edits.SelectMany(static edit => (edit as Edit.Replacement)?.Operands.Prepend(edit.Target) ?? [edit.Target])],
            edits.Select(static (edit, index) => new KeyValuePair<string, string?>(Key(index), (edit as Edit.Replacement)?.Text)).ToImmutableDictionary(StringComparer.Ordinal));

    private static string Key(int index) => nameof(Edit) + index.ToString(CultureInfo.InvariantCulture);

    internal static ImmutableArray<Edit> Read(Diagnostic diagnostic) {
        IReadOnlyList<Location> locations = diagnostic.AdditionalLocations;
        ImmutableArray<(string? Text, int Width)> entries = [
            .. Enumerable.Range(0, diagnostic.Properties.Count)
                .Select(index => diagnostic.Properties.TryGetValue(Key(index), out string? text) ? (Found: true, Text: text) : default)
                .TakeWhile(static row => row.Found)
                .Select(static row => (row.Text, Width: row.Text is null ? 1 : 1 + Slots(row.Text, Edit.Operand).Count())),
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

    // --- [RENDERING]

    internal static ImmutableQueue<(T Item, TextSpan Span)> Place<T>(IEnumerable<(T Item, TextSpan Span, int Length)> items)
        => items.Aggregate((Shift: 0, Positions: ImmutableQueue<(T, TextSpan)>.Empty), static (state, item) => (
            state.Shift + item.Length - item.Span.Length, state.Positions.Enqueue((item.Item, new TextSpan(item.Span.Start + state.Shift, item.Length))))).Positions;

    internal static string Literal(string text)
        => text.IndexOfAny(s_reserved) < 0 ? text : Recipe(SourceText.From(text), []);

    internal static string Recipe(SourceText text, ImmutableArray<TextChange> slots)
        => text.WithChanges(slots.Concat(
            from gap in Gaps(new TextSpan(0, text.Length), slots.Select(static slot => slot.Span).ToImmutableArray().Sort())
            from index in Enumerable.Range(gap.Start, gap.Length)
            where text[index] is Edit.Operand or Edit.Type or Escape
            select new TextChange(new TextSpan(index, 0), Escape.ToString()))).ToString();

    private static IEnumerable<TextSpan> Gaps(TextSpan bounds, ImmutableArray<TextSpan> spans)
        => Enumerable.Range(0, spans.Length + 1).Select(index => {
            int start = index is 0 ? bounds.Start : spans[index - 1].End;
            int end = index < spans.Length ? spans[index].Start : bounds.End;
            return TextSpan.FromBounds(start, Math.Max(start, end));
        });

    private static IEnumerable<int> Slots(string text, char marker) {
        for (int index = 0; index < text.Length; index += text[index] == Escape ? 2 : 1)
            if (text[index] == marker) yield return index;
    }

    internal static string Expand(string text, char marker, IEnumerable<string> values)
        => text.IndexOf(marker) < 0 ? text
            : SourceText.From(text).WithChanges(Slots(text, marker).Zip(values, static (index, value) => new TextChange(new TextSpan(index, 1), value))).ToString();

    private static IEnumerable<(Location Source, TextSpan Span)> Holes(Edit.Replacement replacement)
        => Slots(replacement.Text, Edit.Operand).Zip(replacement.Operands, static (index, operand) => (operand, new TextSpan(index, 1)))
            .Concat(Slots(replacement.Text, Escape).Select(static index => (Location.None, new TextSpan(index, 1))));

    internal static IEnumerable<(Location Source, TextSpan Span)> Copies(Edit.Replacement replacement, int start)
        => Place(Holes(replacement).OrderBy(static part => part.Span).Select(part => (part.Source, new TextSpan(start + part.Span.Start, 1), part.Source.SourceSpan.Length)))
            .Where(static part => part.Item.IsInSource);

    internal static TextChange Render(Edit edit, CancellationToken token)
        => new(edit.Target.SourceSpan, edit switch {
            Edit.Removal => "",
            Edit.Replacement replacement => replacement.Operands.IsEmpty && replacement.Text.IndexOf(Escape) < 0 ? replacement.Text
                : SourceText.From(replacement.Text).WithChanges(Holes(replacement).Select(part => new TextChange(part.Span,
                    part.Source.SourceTree?.GetText(token).ToString(part.Source.SourceSpan) ?? ""))).ToString(),
        });

    // --- [MERGING]

    internal static ImmutableArray<Edit> Merge(ImmutableArray<ImmutableArray<Edit>> groups, CancellationToken token) {
        token.ThrowIfCancellationRequested();
        ImmutableArray<Edit> requested = [.. groups.SelectMany(static group => group)];
        if (requested.All(static edit => edit is Edit.Replacement copy && copy.Operands.All(operand => Contains(copy.Target, operand))) && !HasOverlap(requested)) return requested;

        ImmutableList<ImmutableArray<Edit>> accepted = groups.Aggregate(ImmutableList<ImmutableArray<Edit>>.Empty, (prior, group)
            => token.IsCancellationRequested ? throw new OperationCanceledException(token)
                : prior.Any(other => Conflict(group, other, token)) ? prior : prior.Add(group));
        ImmutableArray<Edit> edits = CombineRemovals([.. accepted.SelectMany(static group => group)], token);
        return Compose(edits, token);
    }

    internal static ImmutableArray<Edit> Compose(ImmutableArray<Edit> edits, CancellationToken token, Func<Edit.Replacement, Location, Edit.Replacement>? bind = null) {
        if (edits.Length < 2) return bind is not null && edits is [Edit.Replacement only] ? [bind(only, only.Target)] : edits;
        ILookup<SyntaxTree, Edit> byTree = edits.ToLookup(static edit => edit.Target.SourceTree!);
        IEnumerable<Edit> roots = bind is null ? Outermost(edits) : edits.Where(edit => !IsCopied(edit, edits));

        Edit Resolve(Edit edit, Location destination, ImmutableHashSet<Location> active) {
            token.ThrowIfCancellationRequested();
            if (edit is not Edit.Replacement source) return edit;

            Edit.Replacement replacement = bind?.Invoke(source, destination) ?? source;
            if (replacement.Operands.IsEmpty) return replacement;

            Edit.Replacement Splice(Location operand) {
                ImmutableArray<Edit> inside = [.. byTree[operand.SourceTree!].Where(inner => !active.Contains(inner.Target) && Contains(operand, inner.Target))];
                if (inside.IsEmpty) return new(operand, Edit.Operand.ToString(), [operand]);

                ImmutableArray<Edit> nested = [
                    .. Outermost(inside).Where(inner => !IsCopied(inner, inside)).OrderBy(static inner => inner.Target.SourceSpan)
                        .Select(inner => Resolve(inner, destination, active.Add(inner.Target))),
                ];
                ImmutableArray<(Location? Gap, Edit.Replacement? Part)> pieces = [
                    .. Gaps(operand.SourceSpan, [.. nested.Select(static part => part.Target.SourceSpan)]).Select((gap, index) => (
                        gap.IsEmpty ? null : Location.Create(operand.SourceTree!, gap),
                        index < nested.Length ? nested[index] as Edit.Replacement : null)),
                ];
                return Assemble(operand, string.Concat(pieces.Select(static piece => (piece.Gap is null ? "" : Edit.Operand.ToString()) + piece.Part?.Text)),
                    pieces.SelectMany(static piece => piece.Gap is null ? piece.Part?.Operands ?? [] : (piece.Part?.Operands ?? []).Insert(0, piece.Gap)),
                    [.. pieces.Select(static piece => piece.Part).OfType<Edit.Replacement>()]);
            }

            ImmutableArray<Edit.Replacement> copies = [.. replacement.Operands.Select(Splice)];
            string text = Expand(replacement.Text, Edit.Operand, copies.Select(static copy => copy.Text));
            return text.Length is 0 ? new Edit.Removal(edit.Target)
                : Assemble(edit.Target, text, copies.SelectMany(static copy => copy.Operands), copies.Insert(0, replacement)) with { Conversion = replacement.Conversion };
        }

        return [.. roots.Select(edit => Resolve(edit, edit.Target, [edit.Target]))];
    }

    private static Edit.Replacement Assemble(Location target, string text, IEnumerable<Location> operands, ImmutableArray<Edit.Replacement> sources)
        => new(target, text, [.. operands]) {
            Members = [.. sources.SelectMany(static source => source.Members)],
            Types = [.. sources.SelectMany(static source => source.Types)],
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

    private static bool IsPrimaryExpression(string text)
        => SyntaxFactory.ParseExpression(text + ".x") is MemberAccessExpressionSyntax { Expression.Span: var span } && span == new TextSpan(0, text.Length);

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
}
