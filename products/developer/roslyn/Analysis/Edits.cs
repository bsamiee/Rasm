using System.Collections.Immutable;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Text;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Analyzers;

// --- [MODELS] --------------------------------------------------------------------------

[InterpolatedStringHandler]
internal readonly ref struct Rewrite(int literalLength, int formattedCount) {
    private readonly StringBuilder _text = new(literalLength + formattedCount);

    private readonly ImmutableArray<Location>.Builder _operands = ImmutableArray.CreateBuilder<Location>(formattedCount);

    private readonly ImmutableArray<ISymbol>.Builder _members = ImmutableArray.CreateBuilder<ISymbol>();

    private readonly ImmutableArray<ITypeSymbol>.Builder _types = ImmutableArray.CreateBuilder<ITypeSymbol>();

    public void AppendLiteral(string text) => _text.Append(text);

    public void AppendFormatted(SyntaxNode operand) => Copy(operand.GetLocation());

    public void AppendFormatted(IOperation operand) => Copy(operand.Syntax.GetLocation());

    public void AppendFormatted(SyntaxToken token) => Copy(token.GetLocation());

    public void AppendFormatted(Location operand) => Copy(operand);

    public void AppendFormatted(IArgumentOperation argument) => Passed(argument, argument.Parameter);

    public void AppendFormatted((IArgumentOperation Argument, IParameterSymbol Target) passed) => Passed(passed.Argument, passed.Target);

    public void AppendFormatted(ITypeSymbol type) {
        _text.Append(Edit.Type);
        _types.Add(type);
    }

    public void AppendFormatted(IEnumerable<IArgumentOperation> items, string? format) {
        foreach ((IArgumentOperation item, int index) in items.Select(static (item, index) => (item, index))) {
            Separate(index, format);
            AppendFormatted(item);
        }
    }

    public void AppendFormatted(IEnumerable<(IArgumentOperation Argument, IParameterSymbol Target)> items, string? format) {
        foreach (((IArgumentOperation Argument, IParameterSymbol Target) item, int index) in items.Select(static (item, index) => (item, index))) {
            Separate(index, format);
            AppendFormatted(item);
        }
    }

    public void AppendFormatted(IEnumerable<ITypeSymbol> items, string? format) {
        foreach ((ITypeSymbol item, int index) in items.Select(static (item, index) => (item, index))) {
            Separate(index, format);
            AppendFormatted(item);
        }
    }

    public void AppendFormatted(IEnumerable<ISymbol> items, string? format) {
        foreach ((ISymbol item, int index) in items.Select(static (item, index) => (item, index))) {
            Separate(index, format);
            AppendFormatted(item);
        }
    }

    public void AppendFormatted(IEnumerable<IOperation> items, string? format) {
        foreach ((IOperation item, int index) in items.Select(static (item, index) => (item, index))) {
            Separate(index, format);
            AppendFormatted(item);
        }
    }

    public void AppendFormatted(IEnumerable<SyntaxNode> items, string? format) {
        foreach ((SyntaxNode item, int index) in items.Select(static (item, index) => (item, index))) {
            Separate(index, format);
            AppendFormatted(item);
        }
    }

    public void AppendFormatted(ISymbol member) => Name(member);

    internal Edit At(Location target) => new(target, _text.ToString(), _operands.ToImmutable()) { Members = _members.ToImmutable(), Types = _types.ToImmutable() };

    private void Copy(Location operand) {
        _text.Append(Edit.Operand);
        _operands.Add(operand);
    }

    private void Separate(int index, string? separator)
        => _text.Append(index > 0 ? separator : null).Append(index > 0 && separator is [.., var last] && last is not '.' && char.GetUnicodeCategory(last) is not UnicodeCategory.OpenPunctuation ? " " : null);

    private void Passed(IArgumentOperation argument, IParameterSymbol? target) {
        if (target is not null && (argument.Syntax is ArgumentSyntax { NameColon: not null } || Reordered(argument))) {
            Name(target);
            _text.Append(": ");
        }

        Copy(argument.Syntax is ArgumentSyntax { RefKindKeyword: var kind, Expression: var value } written
            ? Location.Create(written.SyntaxTree, TextSpan.FromBounds(kind.IsKind(SyntaxKind.None) ? value.SpanStart : kind.SpanStart, written.Span.End))
            : argument.Value.Syntax.GetLocation());
    }

    private static bool Reordered(IArgumentOperation argument)
        => (argument.Parent switch {
            IInvocationOperation call => call.Arguments,
            IObjectCreationOperation made => made.Arguments,
            IPropertyReferenceOperation indexer => indexer.Arguments,
            _ => [],
        }).Where(static held => held.Syntax is ArgumentSyntax).ToImmutableArray() is var written
        && written.OrderBy(static held => held.Syntax.SpanStart).ToImmutableArray().IndexOf(argument) != written.OrderBy(static held => held.Parameter?.Ordinal).ToImmutableArray().IndexOf(argument);

    private void Name(ISymbol member) {
        _text.Append(SyntaxFacts.GetKeywordKind(member.Name) is SyntaxKind.None ? member.Name : "@" + member.Name);
        _members.Add(member);
    }
}

internal readonly record struct Cost(int Lines, int Casts, int Parentheses, int TypeArguments, int Declared, int Types, int Depth) {
    internal static Cost Of(SyntaxNode node, SemanticModel model, ImmutableArray<ITypeSymbol> stated, CancellationToken token) {
        FileLinePositionSpan lines = node.SyntaxTree.GetLineSpan(node.Span, token);
        ImmutableArray<SyntaxNode> parts = [.. node.DescendantNodesAndSelf()];
        ITypeSymbol? Typed(SyntaxNode? name) => name is SimpleNameSyntax { IsVar: false } ? model.GetSymbolInfo(name, token).Symbol as ITypeSymbol : null;
        bool Stated(ITypeSymbol type) => stated.Contains(type, DeclarationComparer.s_shared);
        return new(
            lines.EndLinePosition.Line - lines.StartLinePosition.Line + 1,
            parts.Count(static part => part is CastExpressionSyntax),
            parts.Count(static part => part is ParenthesizedExpressionSyntax or ParenthesizedPatternSyntax),
            parts.OfType<TypeArgumentListSyntax>().Where(list => Typed(list.Parent) is not { } type || !Stated(type)).Sum(static list => list.Arguments.Count),
            node.DescendantTokens().Count(static token => token.IsKind(SyntaxKind.IdentifierToken) && token.Parent is not SimpleNameSyntax),
            parts.Count(part => Typed(part) is { } type && !Stated(type)),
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
            ? Path[0].Held.ChildNodes().Where(node => Edit.Target.SourceSpan.Contains(node.Span)).Aggregate(default(Cost), (sum, node) => sum + Cost.Of(node, Model, [], Draft.Token))
            : Cost.Of(Path[0].Held, Model, [], Draft.Token) with { Depth = Level(Path[0].Held) };

    internal Cost Written => Edit.Text is "" || Bound is null ? default : Cost.Of(Path[0].Written, Bound, [.. Edit.Members.OfType<ITypeSymbol>().SelectMany(static type => Chain<ITypeSymbol>(type, static held => held.ContainingType))], Draft.Token) with { Depth = Level(Path[0].Written) };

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
        => Expression(Path[0].Held) is not { } held || Expression(Path[0].Written) is not { } written
        || Model.GetOperation(held, Draft.Token)?.Parent is IExpressionStatementOperation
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
        return names.All(name => name.Origin is { } origin ? Alike(Named(origin), name.Symbol) || Edit.Rebound.Any(member => Alike(member, name.Symbol)) : name.Symbol is not null)
            && Edit.Members.All(member => names.Any(name => name.Origin is null && (member is IParameterSymbol { Name: var given }
                ? name.Symbol is IParameterSymbol { Name: var bound } && string.Equals(given, bound, StringComparison.Ordinal)
                : Alike(member, name.Symbol))));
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
    private static readonly SymbolDisplayFormat s_written = SymbolDisplayFormat.MinimallyQualifiedFormat.AddMiscellaneousOptions(SymbolDisplayMiscellaneousOptions.EscapeKeywordIdentifiers);

    // --- [EDITS]

    internal static Edit Replace(SyntaxNode target, Rewrite rewrite) => rewrite.At(target.GetLocation());

    internal static ImmutableArray<Edit> Fold(SyntaxNode site, IOperation read, SyntaxNode body, SemanticModel model, CancellationToken token) {
        (ISymbol? member, IOperation? instance, ImmutableArray<IArgumentOperation> arguments) = read switch {
            IInvocationOperation call => (call.TargetMethod, call.Instance, call.Arguments),
            IMemberReferenceOperation reference => (reference.Member, reference.Instance, ImmutableArray<IArgumentOperation>.Empty),
            _ => (null, null, []),
        };
        IOperation? receiver = instance is null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } ? null : instance;
        Edit? Substituted(SyntaxNode node)
            => (node, model.GetSymbolInfo(node, token).Symbol) switch {
                (ThisExpressionSyntax, _) when receiver is { } held => Replace(node, $"{held}"),
                (IdentifierNameSyntax, IParameterSymbol parameter) when Same(parameter.ContainingSymbol, member) => read is IMethodReferenceOperation
                    ? Replace(node, $"{parameter}")
                    : arguments.FirstOrDefault(argument => argument.Parameter?.Ordinal == parameter.Ordinal) is { Value: var value } ? Replace(node, $"{value}") : null,
                (IdentifierNameSyntax, ITypeParameterSymbol type) when member is IMethodSymbol method && Same(type.ContainingSymbol, method) => Replace(node, $"{method.TypeArguments[type.Ordinal]}"),
                (SimpleNameSyntax name, { IsStatic: false, Kind: SymbolKind.Field or SymbolKind.Property or SymbolKind.Method or SymbolKind.Event, ContainingType: { } owner })
                    when receiver is { } held && !(name.Parent is MemberAccessExpressionSyntax access && access.Name == name)
                    && name.Parent is not (MemberBindingExpressionSyntax or NameColonSyntax) && Derives(member?.ContainingType, owner) => Replace(node, $"{held}.{node}"),
                _ => null,
            };
        return [
            (member, read) switch {
                (IMethodSymbol { Parameters: [var only] }, IMethodReferenceOperation) => Replace(site, $"{only} => {body}"),
                (IMethodSymbol { Parameters: var parameters }, IMethodReferenceOperation) => Replace(site, $"({parameters:,}) => {body}"),
                _ => Replace(site, $"{body}"),
            },
            .. body.DescendantNodesAndSelf().Where(static node => node is SimpleNameSyntax or ThisExpressionSyntax).Select(Substituted).OfType<Edit>(),
        ];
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
        return Separates(next) ? Changes.Cleared(first, next, token) : Separates(previous) ? TextSpan.FromBounds(previous.SpanStart, last.Span.End) : Changes.Cleared(first, last, token);
    }

    // --- [REPORTS]

    internal static Diagnostic With(
        this DiagnosticDescriptor rule, Location site, SemanticModel model, ImmutableArray<Edit> edits, CancellationToken token, params ImmutableArray<object?> arguments)
        => rule.Fitted(site, model, edits, token, arguments) ?? Diagnostic.Create(rule, site, [.. arguments]);

    internal static Diagnostic? Fitted(
        this DiagnosticDescriptor rule, Location site, SemanticModel model, ImmutableArray<Edit> edits, CancellationToken token, params ImmutableArray<object?> arguments)
        => edits.Select(edit => Typed(edit, model)).ToImmutableArray() is var typed
            && typed.Where(edit => !Inner(edit, typed)).Select(edit => Flattened(edit, typed)).ToImmutableArray() is { IsEmpty: false } flat && Fits(flat, model, token)
            ? Diagnostic.Create(rule, site, Changes.Located(flat), Changes.Stored(flat), [.. arguments])
            : null;

    private static bool Inner(Edit edit, ImmutableArray<Edit> edits) => edits.Any(outer => outer != edit && outer.Operands.Any(operand => Changes.Holds(operand, edit.Target)));

    private static Edit Flattened(Edit edit, ImmutableArray<Edit> edits)
        => edit.Operands.Select(operand => Spliced(operand, edits.Remove(edit))).ToImmutableArray() is var spliced
            ? edit with {
                Text = string.Concat(edit.Text.Split(Edit.Operand).Zip(spliced.Select(static piece => piece.Text).Append(""), static (literal, piece) => literal + piece)),
                Operands = [.. spliced.SelectMany(static piece => piece.Operands)],
                Members = [.. edit.Members, .. spliced.SelectMany(static piece => piece.Members)],
                Rebound = [.. edit.Rebound, .. spliced.SelectMany(static piece => piece.Rebound)],
            }
            : edit;

    private static (string Text, ImmutableArray<Location> Operands, ImmutableArray<ISymbol> Members, ImmutableArray<ISymbol> Rebound) Spliced(Location operand, ImmutableArray<Edit> edits) {
        ImmutableArray<Edit> inside = [.. edits.Where(edit => Changes.Holds(operand, edit.Target))];
        ImmutableArray<Edit> outermost = [.. inside.Where(edit => !Inner(edit, inside) && !inside.Any(other => other != edit && Changes.Holds(other.Target, edit.Target))).OrderBy(static edit => edit.Target.SourceSpan.Start)];
        ImmutableArray<Edit> flat = [.. outermost.Select(edit => Flattened(edit, inside))];
        ImmutableArray<int> bounds = [operand.SourceSpan.Start, .. flat.SelectMany(static edit => new[] { edit.Target.SourceSpan.Start, edit.Target.SourceSpan.End }), operand.SourceSpan.End];
        ImmutableArray<Location> kept = [
            .. Enumerable.Range(0, flat.Length + 1).Select(index => Location.Create(operand.SourceTree!, TextSpan.FromBounds(bounds[2 * index], bounds[2 * index + 1]))),
        ];
        return (
            string.Concat(kept.Zip(flat.Select(static edit => edit.Text).Append(""), static (piece, text) => (piece.SourceSpan.IsEmpty ? "" : Edit.Operand.ToString()) + text)),
            [.. kept.Zip(flat.Select(static edit => edit.Operands).Append([]), static (piece, operands) => piece.SourceSpan.IsEmpty ? operands : operands.Insert(0, piece)).SelectMany(static held => held)],
            [.. flat.SelectMany(static edit => edit.Members)],
            [.. flat.SelectMany(static edit => edit.Rebound)]);
    }

    private static Edit Typed(Edit edit, SemanticModel model)
        => edit.Types.IsEmpty || edit.Target.SourceTree is not { } tree ? edit
            : (tree == model.SyntaxTree ? model : model.Compilation.GetSemanticModel(tree)) is var read
                ? edit with {
                    Text = string.Concat(edit.Text.Split(Edit.Type).Zip(
                        edit.Types.Select(type => type.ToMinimalDisplayString(read, edit.Target.SourceSpan.Start, s_written)).Append(""), static (text, type) => text + type)),
                    Members = [.. edit.Members, .. edit.Types.SelectMany(Named)],
                    Types = [],
                }
                : edit;

    private static IEnumerable<ISymbol> Named(ITypeSymbol type)
        => type switch {
            IArrayTypeSymbol array => Named(array.ElementType),
            INamedTypeSymbol { IsTupleType: true, TupleElements: var elements } => elements.SelectMany(static element => Named(element.Type)),
            INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T, TypeArguments: [var held] } => Named(held),
            INamedTypeSymbol { SpecialType: not SpecialType.None } => [],
            INamedTypeSymbol named => named.TypeArguments.SelectMany(Named).Prepend(named),
            ITypeParameterSymbol => [type],
            _ => [],
        };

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
