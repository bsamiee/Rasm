using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using System.Text;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Analyzers;

// --- [MODELS] --------------------------------------------------------------------------

[InterpolatedStringHandler]
internal readonly ref struct Rewrite(int literalLength, int formattedCount) {
    private readonly StringBuilder _text = new(literalLength + formattedCount);

    private readonly ImmutableArray<Location>.Builder _operands = ImmutableArray.CreateBuilder<Location>(formattedCount);

    private readonly ImmutableArray<ISymbol>.Builder _members = ImmutableArray.CreateBuilder<ISymbol>();

    public void AppendLiteral(string text) => _text.Append(text);

    public void AppendFormatted(SyntaxNode operand) => Copy(operand.GetLocation());

    public void AppendFormatted(IOperation operand) => Copy(operand.Syntax.GetLocation());

    public void AppendFormatted(SyntaxToken token) => Copy(token.GetLocation());

    public void AppendFormatted(IMethodSymbol member) => Name(member);

    public void AppendFormatted(IPropertySymbol member) => Name(member);

    public void AppendFormatted(IFieldSymbol member) => Name(member);

    public void AppendFormatted(IParameterSymbol given) => Name(given);

    internal Edit At(Location target) => new(target, _text.ToString(), _operands.ToImmutable()) { Members = _members.ToImmutable() };

    private void Copy(Location operand) {
        _text.Append(Edit.Operand);
        _operands.Add(operand);
    }

    private void Name(ISymbol member) {
        _text.Append(SyntaxFacts.GetKeywordKind(member.Name) is SyntaxKind.None ? member.Name : "@" + member.Name);
        _members.Add(member);
    }
}

internal readonly record struct Cost(int Lines, int Casts, int Parentheses, int TypeArguments, int Declared, int Types, int Depth) {
    internal static Cost Of(SyntaxNode node, SemanticModel model, CancellationToken token) {
        FileLinePositionSpan lines = node.SyntaxTree.GetLineSpan(node.Span, token);
        ImmutableArray<SyntaxNode> parts = [.. node.DescendantNodesAndSelf()];
        return new(
            lines.EndLinePosition.Line - lines.StartLinePosition.Line + 1,
            parts.Count(static part => part is CastExpressionSyntax),
            parts.Count(static part => part is ParenthesizedExpressionSyntax or ParenthesizedPatternSyntax),
            parts.OfType<TypeArgumentListSyntax>().Sum(static list => list.Arguments.Count),
            node.DescendantTokens().Count(static token => token.IsKind(SyntaxKind.IdentifierToken) && token.Parent is not SimpleNameSyntax),
            parts.OfType<SimpleNameSyntax>().Count(name => !name.IsVar && model.GetSymbolInfo(name, token).Symbol is ITypeSymbol),
            Depth: 0);
    }

    public static Cost operator +(Cost left, Cost right)
        => new(
            left.Lines + right.Lines, left.Casts + right.Casts, left.Parentheses + right.Parentheses, left.TypeArguments + right.TypeArguments,
            left.Declared + right.Declared, left.Types + right.Types, Math.Max(left.Depth, right.Depth));

    internal bool Within(Cost replaced)
        => Lines <= replaced.Lines && Casts <= replaced.Casts && Parentheses <= replaced.Parentheses && TypeArguments <= replaced.TypeArguments
            && Declared <= replaced.Declared && Types <= replaced.Types && Depth <= Math.Max(Analyzers.Depth.Limit, replaced.Depth);
}

internal sealed record Draft(SyntaxTree Source, ImmutableArray<Edit> Held, CancellationToken Token) {
    internal SyntaxTree Edited { get; } = Source.WithChangedText(Source.GetText(Token).WithChanges(Changes.Composed(Source, Held, Token)));

    internal bool Parses => !Edited.GetDiagnostics(Token).Skip(Source.GetDiagnostics(Token).Count()).Any();

    internal int Shifted(int position) => position + Held.Where(edit => edit.Target.SourceSpan.End <= position).Sum(Growth);

    internal TextSpan Written(Edit edit) => new(Shifted(edit.Target.SourceSpan.Start), edit.Target.SourceSpan.Length + Growth(edit));

    internal IEnumerable<(Location Source, TextSpan Written)> Copies(Edit edit)
        => edit.Operands.Select((operand, index) => (operand, new TextSpan(
            Written(edit).Start + edit.Text.Split(Edit.Operand).Take(index + 1).Sum(static literal => literal.Length) + edit.Operands.Take(index).Sum(static copied => copied.SourceSpan.Length),
            operand.SourceSpan.Length)));

    internal Location? Origin(int position)
        => Held.Any(edit => Written(edit).Contains(position))
            ? Held.SelectMany(Copies).Where(copy => copy.Written.Contains(position))
                .Select(copy => Location.Create(copy.Source.SourceTree!, new TextSpan(copy.Source.SourceSpan.Start + position - copy.Written.Start, 0))).FirstOrDefault()
            : Location.Create(Source, new TextSpan(position - Held.Where(edit => Written(edit).End <= position).Sum(Growth), 0));

    private static int Growth(Edit edit) => edit.Text.Length + edit.Operands.Sum(static operand => operand.SourceSpan.Length - 1) - edit.Target.SourceSpan.Length;
}

internal sealed record Site(Draft Draft, Edit Edit, ImmutableArray<(SyntaxNode Held, SyntaxNode Written)> Path, SemanticModel Model, SemanticModel? Bound) {
    internal Cost Replaced
        => Edit.Text is ""
            ? Path[0].Held.ChildNodes().Where(node => Edit.Target.SourceSpan.Contains(node.Span)).Aggregate(default(Cost), (sum, node) => sum + Cost.Of(node, Model, Draft.Token))
            : Cost.Of(Path[0].Held, Model, Draft.Token) with { Depth = Level(Path[0].Held) };

    internal Cost Written => Edit.Text is "" || Bound is null ? default : Cost.Of(Path[0].Written, Bound, Draft.Token) with { Depth = Level(Path[0].Written) };

    internal bool Binds
        => Bound is not { } bound
        || ((Edit.Text is "" || (Converts(bound) && Names(bound))) && Path.Skip(Edit.Text is "" ? 0 : 1).All(pair => Keeps(pair.Held, pair.Written, bound)));

    // --- [PLACEMENT]

    internal static Site? Of(Draft draft, Edit edit, SemanticModel model) {
        ImmutableArray<(SyntaxNode Held, SyntaxNode Written)> path = edit.Text is "" ? Without(draft, edit.Target.SourceSpan) : With(draft, edit);
        int container = path.Select(static (pair, index) => Speculates(pair.Held) && Speculates(pair.Written) ? index : -1).DefaultIfEmpty(-1).Max();
        return path.IsEmpty ? null : new(
            draft, edit, container < 0 ? path : [.. path.Take(container + 1)], model,
            container < 0 && edit.Text is "" ? null
                : (container < 0 ? null : Speculated(model, path[container].Held.SpanStart, path[container].Written))
                    ?? model.Compilation.ReplaceSyntaxTree(draft.Source, draft.Edited).GetSemanticModel(draft.Edited));
    }

    private static ImmutableArray<(SyntaxNode Held, SyntaxNode Written)> With(Draft draft, Edit edit)
        => Whole(draft.Source, edit.Target.SourceSpan, draft.Token) is { } held && Whole(draft.Edited, draft.Written(edit), draft.Token) is { } written
            && draft.Copies(edit).All(copy
                => Whole(copy.Source.SourceTree!, copy.Source.SourceSpan, draft.Token) is null || Whole(draft.Edited, copy.Written, draft.Token) is not null)
            && held.Ancestors().Select(static node => node.RawKind).SequenceEqual(written.Ancestors().Select(static node => node.RawKind))
            ? [.. held.AncestorsAndSelf().Zip(written.AncestorsAndSelf(), static (before, after) => (before, after))]
            : [];

    private static ImmutableArray<(SyntaxNode Held, SyntaxNode Written)> Without(Draft draft, TextSpan target) {
        SyntaxNode root = draft.Source.GetRoot(draft.Token);
        SyntaxNode parent = root.FindNode(target).AncestorsAndSelf().FirstOrDefault(node => !target.Contains(node.Span)) ?? root;
        SyntaxToken last = parent.GetLastToken(includeZeroWidth: true);
        SyntaxToken kept = target.Contains(last.Span) ? root.FindToken(target.Start).GetPreviousToken() : last;
        return kept.Parent is { } held && draft.Edited.GetRoot(draft.Token).FindToken(draft.Shifted(kept.SpanStart)).Parent is { } written
            && held.AncestorsAndSelf().Select(static node => node.RawKind).SequenceEqual(written.AncestorsAndSelf().Select(static node => node.RawKind))
            ? [.. held.AncestorsAndSelf().Zip(written.AncestorsAndSelf(), static (before, after) => (before, after)).SkipWhile(pair => pair.before != parent)]
            : [];
    }

    private static SyntaxNode? Whole(SyntaxTree tree, TextSpan span, CancellationToken token)
        => tree.GetRoot(token).FindNode(span, getInnermostNodeForTie: true).AncestorsAndSelf().TakeWhile(node => node.Span == span).LastOrDefault();

    private static int Level(SyntaxNode node) => node.FirstAncestorOrSelf<MemberDeclarationSyntax>() is { } member ? Depth.Of(member) : 0;

    // --- [BINDING]

    private static bool Speculates(SyntaxNode node)
        => node is (StatementSyntax and not BlockSyntax) or ArrowExpressionClauseSyntax or EqualsValueClauseSyntax or ConstructorInitializerSyntax or AttributeSyntax;

    private static SemanticModel? Speculated(SemanticModel model, int position, SyntaxNode written)
        => written switch {
            StatementSyntax statement when model.TryGetSpeculativeSemanticModel(position, statement, out SemanticModel? bound) => bound,
            ArrowExpressionClauseSyntax body when model.TryGetSpeculativeSemanticModel(position, body, out SemanticModel? bound) => bound,
            EqualsValueClauseSyntax value when model.TryGetSpeculativeSemanticModel(position, value, out SemanticModel? bound) => bound,
            ConstructorInitializerSyntax initializer when model.TryGetSpeculativeSemanticModel(position, initializer, out SemanticModel? bound) => bound,
            AttributeSyntax attribute when model.TryGetSpeculativeSemanticModel(position, attribute, out SemanticModel? bound) => bound,
            _ => null,
        };

    private bool Converts(SemanticModel bound)
        => Expression(Path[0].Held) is not { Parent: not ExpressionStatementSyntax } held || Expression(Path[0].Written) is not { } written
        || Model.GetTypeInfo(held, Draft.Token).ConvertedType is { SpecialType: SpecialType.System_Void }
        || (Typed(held, written, bound) && (bound.GetTypeInfo(written, Draft.Token).ConvertedType is null || bound.GetConversion(written, Draft.Token).IsImplicit));

    private bool Keeps(SyntaxNode held, SyntaxNode written, SemanticModel bound)
        => held is not ExpressionSyntax
        || ((held is AnonymousFunctionExpressionSyntax || Alike(Model.GetSymbolInfo(held, Draft.Token).Symbol, bound.GetSymbolInfo(written, Draft.Token).Symbol))
            && Typed(held, written, bound));

    private bool Names(SemanticModel bound) {
        ImmutableArray<(SimpleNameSyntax Name, ISymbol? Symbol, Location? Origin)> names = [
            .. Path[0].Written.DescendantNodesAndSelf().OfType<SimpleNameSyntax>()
                .Select(name => (name, bound.GetSymbolInfo(name, Draft.Token).Symbol, Draft.Origin(name.SpanStart))),
        ];
        return names.All(name => name.Origin is { } origin ? Alike(Named(origin), name.Symbol) : name is { Symbol: not null, Name.Parent: not NameColonSyntax { Parent: ArgumentSyntax } })
            && Edit.Members.All(member => names.Any(name => name.Origin is null && Alike(member, name.Symbol)));
    }

    private ISymbol? Named(Location origin)
        => (origin.SourceTree == Model.SyntaxTree ? Model : Model.Compilation.GetSemanticModel(origin.SourceTree!)) is var model
            && origin.SourceTree!.GetRoot(Draft.Token).FindToken(origin.SourceSpan.Start).Parent is { } node
            ? node is SimpleNameSyntax ? model.GetSymbolInfo(node, Draft.Token).Symbol : model.GetDeclaredSymbol(node, Draft.Token)
            : null;

    private bool Alike(ISymbol? held, ISymbol? bound)
        => held is null ? bound is null
            : bound is not null && (bound.Kind == held.Kind || (held, bound) is (IRangeVariableSymbol, IParameterSymbol))
                && (Same(held, bound) || bound.Locations.Where(static location => location.IsInSource)
                .Select(location => location.SourceTree == Draft.Edited ? Draft.Origin(location.SourceSpan.Start) : location)
                .Any(origin => origin is not null && held.Locations.Any(declared => declared.SourceTree == origin.SourceTree && declared.SourceSpan.Start == origin.SourceSpan.Start)));

    private bool Typed(SyntaxNode held, SyntaxNode written, SemanticModel bound)
        => (Model.GetTypeInfo(held, Draft.Token).ConvertedType, bound.GetTypeInfo(written, Draft.Token).ConvertedType) is var (kept, changed)
        && (SymbolEqualityComparer.Default.Equals(kept, changed)
            || (bound.Compilation != Model.Compilation && kept is not null && changed is not null
                && string.Equals(DocumentationCommentId.CreateReferenceId(kept), DocumentationCommentId.CreateReferenceId(changed), StringComparison.Ordinal)));

    private static ExpressionSyntax? Expression(SyntaxNode node)
        => node.DescendantNodesAndSelf().TakeWhile(held => held.Span == node.Span).OfType<ExpressionSyntax>().FirstOrDefault();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Edits {

    // --- [EDITS]

    internal static Edit Replace(SyntaxNode target, Rewrite rewrite) => rewrite.At(target.GetLocation());

    internal static Edit Fold(SyntaxNode read, SyntaxNode body, ImmutableDictionary<ISymbol, SyntaxNode> arguments, SemanticModel model, CancellationToken token) {
        IEnumerable<SyntaxNode> Given(IdentifierNameSyntax name)
            => model.GetSymbolInfo(name, token).Symbol is { } symbol && arguments.TryGetValue(symbol, out SyntaxNode? argument) ? [argument] : [];
        ImmutableArray<(TextSpan Name, Location Argument)> uses = [
            .. from name in body.DescendantNodesAndSelf().OfType<IdentifierNameSyntax>()
               from argument in Given(name)
               select (name.Span, argument.GetLocation()),
        ];
        IEnumerable<Location> kept = uses.Select(static use => use.Name.End).Prepend(body.SpanStart)
            .Zip(uses.Select(static use => use.Name.Start).Append(body.Span.End), (start, end) => Location.Create(body.SyntaxTree, TextSpan.FromBounds(start, end)));
        ImmutableArray<Location> operands = [
            .. kept.SelectMany((piece, index) => uses.Skip(index).Take(1).Select(static use => use.Argument).Prepend(piece)).Where(static piece => !piece.SourceSpan.IsEmpty),
        ];
        return new(read.GetLocation(), new string(Edit.Operand, operands.Length), operands);
    }

    internal static Edit Remove(SyntaxNode target, CancellationToken token)
        => new(Location.Create(target.SyntaxTree, Separated(target is AttributeSyntax { Parent: AttributeListSyntax { Attributes.Count: 1 } list } ? list : target, token)), "", []);

    internal static Edit Space(SyntaxToken before, string whitespace)
        => new(Location.Create(before.SyntaxTree!, TextSpan.FromBounds(before.GetPreviousToken().Span.End, before.SpanStart)), whitespace, []);

    internal static Edit Comma(SyntaxToken last, bool present)
        => present ? new(Location.Create(last.SyntaxTree!, new TextSpan(last.Span.End, 0)), ",", []) : new(last.GetNextToken().GetLocation(), "", []);

    private static TextSpan Separated(SyntaxNode target, CancellationToken token) {
        (SyntaxToken first, SyntaxToken last) = (target.GetFirstToken(), target.GetLastToken());
        (SyntaxToken previous, SyntaxToken next) = (first.GetPreviousToken(), last.GetNextToken());
        bool Separates(SyntaxToken mark) => mark.IsKind(SyntaxKind.CommaToken) && mark.Parent == target.Parent;
        return Separates(next) ? Cleared(first, next, token) : Separates(previous) ? TextSpan.FromBounds(previous.SpanStart, last.Span.End) : Cleared(first, last, token);
    }

    private static TextSpan Cleared(SyntaxToken first, SyntaxToken last, CancellationToken token) {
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

    // --- [REPORTS]

    internal static Diagnostic With(
        this DiagnosticDescriptor rule, Location site, SemanticModel model, ImmutableArray<Edit> edits, CancellationToken token, params ImmutableArray<object?> arguments)
        => rule.Fitted(site, model, edits, token, arguments) ?? Diagnostic.Create(rule, site, [.. arguments]);

    internal static Diagnostic? Fitted(
        this DiagnosticDescriptor rule, Location site, SemanticModel model, ImmutableArray<Edit> edits, CancellationToken token, params ImmutableArray<object?> arguments)
        => !edits.IsEmpty && Fits(edits, model, token) ? Diagnostic.Create(rule, site, Changes.Located(edits), Changes.Stored(edits), [.. arguments]) : null;

    private static bool Fits(ImmutableArray<Edit> edits, SemanticModel model, CancellationToken token)
        => !edits.Any(edit => Overlaps(edit, edits) || Uncomments(edit, edits, token)) && (edits.All(edit => Laid(edit, token)) || Stands([
            .. from draft in edits.GroupBy(static edit => edit.Target.SourceTree!, (tree, held) => new Draft(tree, [.. held], token))
               let read = draft.Source == model.SyntaxTree ? model : model.Compilation.GetSemanticModel(draft.Source)
               from edit in draft.Held
               where !Laid(edit, token)
               select draft.Parses ? Site.Of(draft, edit, read) : null,
        ]));

    private static bool Stands(ImmutableArray<Site?> sites)
        => sites.OfType<Site>().ToImmutableArray() is var placed && placed.Length == sites.Length
        && placed.Aggregate(default(Cost), static (sum, site) => sum + site.Written).Within(placed.Aggregate(default(Cost), static (sum, site) => sum + site.Replaced))
        && placed.All(static site => site.Binds);

    private static bool Overlaps(Edit edit, ImmutableArray<Edit> edits)
        => edits.Any(other => other != edit && (Changes.Meets(edit.Target, other.Target) || other.Operands.Any(operand => Changes.Holds(operand, edit.Target))));

    private static bool Uncomments(Edit edit, ImmutableArray<Edit> edits, CancellationToken token)
        => edit.Target.SourceTree!.GetRoot(token).DescendantTrivia(edit.Target.SourceSpan).Any(trivia =>
            trivia.Kind() is not (SyntaxKind.WhitespaceTrivia or SyntaxKind.EndOfLineTrivia) && edit.Target.SourceSpan.OverlapsWith(trivia.Span)
            && !edits.Any(held => held.Operands.Any(operand => operand.SourceTree == edit.Target.SourceTree && operand.SourceSpan.Contains(trivia.Span))));

    private static bool Laid(Edit edit, CancellationToken token)
        => edit.Operands.IsEmpty && (edit.Text + edit.Target.SourceTree!.GetText(token).ToString(edit.Target.SourceSpan)).All(static mark => mark is ',' || char.IsWhiteSpace(mark));
}
