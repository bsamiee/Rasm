using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Analyzers;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct Edit(Location Target, string Text, ImmutableArray<Location> Operands) {
    internal const char Operand = '\uFFFC';

    internal ImmutableArray<ISymbol> Members { get; init; } = [];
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
        => findings.OrderBy(static finding => finding.Location.SourceTree?.FilePath, StringComparer.Ordinal).ThenBy(static finding => finding.Location.SourceSpan)
            .Select(Read)
            .Aggregate(ImmutableArray<Edit>.Empty, (held, edits) => edits.Any(edit => held.Any(other => Clash(edit, edits, other, held, token))) ? held : held.AddRange(edits));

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
        => Meets(edit.Target, other.Target) && !Nested(edit, held, token) && !Nested(other, edits, token);

    private static bool Nested(Edit edit, ImmutableArray<Edit> edits, CancellationToken token)
        => edits.Any(outer => outer.Operands.Any(operand => Holds(operand, edit.Target) && (operand != edit.Target || Tight(Applied(edit, [], token)))));

    private static bool Tight(string text)
        => SyntaxFactory.ParseExpression(text + ".x") is MemberAccessExpressionSyntax { Expression.Span: var held } && held == new TextSpan(0, text.Length);
}
