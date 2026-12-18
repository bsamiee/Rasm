using System.Collections.Immutable;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Text;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz;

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

    public void AppendFormatted(IEnumerable<IArgumentOperation> items, string? format)
        => Join(items, format, static (rewrite, item) => rewrite.AppendFormatted(item));

    public void AppendFormatted(IEnumerable<(IArgumentOperation Argument, IParameterSymbol Target)> items, string? format)
        => Join(items, format, static (rewrite, item) => rewrite.AppendFormatted(item));

    public void AppendFormatted(IEnumerable<ITypeSymbol> items, string? format)
        => Join(items, format, static (rewrite, item) => rewrite.AppendFormatted(item));

    public void AppendFormatted(IEnumerable<ISymbol> items, string? format)
        => Join(items, format, static (rewrite, item) => rewrite.AppendFormatted(item));

    public void AppendFormatted(IEnumerable<IOperation> items, string? format)
        => Join(items, format, static (rewrite, item) => rewrite.AppendFormatted(item));

    public void AppendFormatted(IEnumerable<SyntaxNode> items, string? format)
        => Join(items, format, static (rewrite, item) => rewrite.AppendFormatted(item));

    public void AppendFormatted(ISymbol member) => Name(member);

    private delegate void Append<in T>(Rewrite rewrite, T item);

    private void Join<T>(IEnumerable<T> items, string? separator, Append<T> append) {
        using IEnumerator<T> values = items.GetEnumerator();
        if (!values.MoveNext()) return;

        append(this, values.Current);
        string? gap = separator is [.., var last] && last is not '.' && char.GetUnicodeCategory(last) is not UnicodeCategory.OpenPunctuation ? separator + " " : separator;
        while (values.MoveNext()) {
            _text.Append(gap);
            append(this, values.Current);
        }
    }

    internal Edit At(Location target) => new(target, _text.ToString(), _operands.ToImmutable()) { Members = _members.ToImmutable(), Types = _types.ToImmutable() };

    private void Copy(Location operand) {
        _text.Append(Edit.Operand);
        _operands.Add(operand);
    }

    private void Passed(IArgumentOperation argument, IParameterSymbol? target) {
        if (argument.Syntax is not ArgumentSyntax { NameColon: { } name } written || target is null || Same(argument.Parameter, target)) {
            Copy(argument.Syntax is ArgumentSyntax ? argument.Syntax.GetLocation() : argument.Value.Syntax.GetLocation());
            return;
        }

        Name(target);
        Copy(Location.Create(written.SyntaxTree, TextSpan.FromBounds(name.Name.Span.End, written.Span.End)));
    }

    internal static string Identifier(ISymbol member)
        => SyntaxFacts.GetKeywordKind(member.Name) is SyntaxKind.None ? member.Name : "@" + member.Name;

    private void Name(ISymbol member) {
        _text.Append(Identifier(member));
        _members.Add(member);
    }
}

internal readonly record struct Cost(int Lines, int Casts, int Parentheses, int TypeArguments, int Declared, int Types, int Depth) {
    internal static Cost Of(SyntaxNode node, SemanticModel model, ImmutableArray<ITypeSymbol> stated, CancellationToken token) {
        FileLinePositionSpan lines = node.SyntaxTree.GetLineSpan(node.Span, token);
        ImmutableArray<SyntaxNode> parts = [.. node.DescendantNodesAndSelf()];
        ILookup<bool, SimpleNameSyntax> names = parts.OfType<SimpleNameSyntax>().Where(static name => !name.IsVar)
            .Select(name => (Name: name, Type: model.GetSymbolInfo(name, token).Symbol as ITypeSymbol))
            .Where(static row => row.Type is not null)
            .ToLookup(row => stated.Contains(row.Type!, DeclarationComparer.s_shared), static row => row.Name);
        return new(
            lines.EndLinePosition.Line - lines.StartLinePosition.Line + 1,
            parts.Count(static part => part is CastExpressionSyntax),
            parts.Count(static part => part is ParenthesizedExpressionSyntax or ParenthesizedPatternSyntax),
            parts.OfType<TypeArgumentListSyntax>().Where(list => list.Parent is not SimpleNameSyntax parent || !names[true].Contains(parent))
                .Sum(static list => list.Arguments.Count),
            node.DescendantTokens().Count(static token => token.IsKind(SyntaxKind.IdentifierToken) && token.Parent is not SimpleNameSyntax),
            names[false].Count(),
            Depth: 0);
    }

    public static Cost operator +(Cost left, Cost right)
        => new(
            left.Lines + right.Lines, left.Casts + right.Casts, left.Parentheses + right.Parentheses, left.TypeArguments + right.TypeArguments,
            left.Declared + right.Declared, left.Types + right.Types, Math.Max(left.Depth, right.Depth));

    internal bool Within(Cost replaced)
        => Lines <= replaced.Lines && Casts <= replaced.Casts && Parentheses <= replaced.Parentheses && TypeArguments <= replaced.TypeArguments
            && Declared <= replaced.Declared && Types <= replaced.Types && Depth <= Math.Max(Taraz.Depth.Limit, replaced.Depth);
}

internal sealed class Draft(SyntaxTree source, ImmutableArray<Edit> held, SemanticModel model, CancellationToken token) {
    internal SyntaxTree Source { get; } = source;

    internal ImmutableArray<Edit> Held { get; } = [.. held.OrderBy(static edit => edit.Target.SourceSpan)];

    internal CancellationToken Token { get; } = token;

    internal SyntaxTree Edited { get; } = source.WithChangedText(source.GetText(token).WithChanges(TextChanges.Composed(source, held, token)));

    internal SemanticModel Model => field ??= Read(Source);

    internal SemanticModel Bound => field ??= model.Compilation.ReplaceSyntaxTree(Source, Edited).GetSemanticModel(Edited);

    private readonly Dictionary<SyntaxTree, SemanticModel> _models = new() { [model.SyntaxTree] = model };

    internal SemanticModel Read(SyntaxTree tree)
        => _models.TryGetValue(tree, out SemanticModel? read) ? read : _models[tree] = model.Compilation.GetSemanticModel(tree);

    private readonly Dictionary<SyntaxNode, int> _levels = [];

    internal int Level(SyntaxNode node)
        => node.FirstAncestorOrSelf<MemberDeclarationSyntax>() is not { } member ? 0
            : _levels.TryGetValue(member, out int depth) ? depth : _levels[member] = Depth.Of(member);

    private bool? _parses;

    internal bool Parses => _parses ??= !Edited.GetDiagnostics(Token).Any(error => error.Severity is DiagnosticSeverity.Error
        && (Origin(error.Location.SourceSpan.Start) is not { } origin || origin.SourceTree != Source || !Source.GetDiagnostics(Token)
            .Any(before => string.Equals(before.Id, error.Id, StringComparison.Ordinal) && before.Location.SourceSpan.Start == origin.SourceSpan.Start)));

    internal int Shifted(int position) => position + Held.TakeWhile(edit => edit.Target.SourceSpan.End <= position).Sum(Growth);

    internal TextSpan Written(Edit edit)
        => new(edit.Target.SourceSpan.Start + Held.TakeWhile(other => other.Target != edit.Target).Sum(Growth), edit.Target.SourceSpan.Length + Growth(edit));

    private ImmutableArray<(Location Source, TextSpan Written)> Copies
        => field.IsDefault ? field = [.. Held.SelectMany(Copied)] : field;

    private IEnumerable<(Location Source, TextSpan Written)> Copied(Edit edit) {
        int offset = Written(edit).Start;
        int index = 0;
        foreach (char mark in edit.Text) {
            if (mark is Edit.Operand) {
                Location operand = edit.Operands[index++];
                yield return (operand, new(offset, operand.SourceSpan.Length));
                offset += operand.SourceSpan.Length;
            } else offset++;
        }
    }

    internal bool Intact(Edit edit)
        => Copies.Where(copy => Written(edit).Contains(copy.Written)).All(copy =>
            Site.Whole(copy.Source.SourceTree!, copy.Source.SourceSpan, Token) is null || Site.Whole(Edited, copy.Written, Token) is not null);

    internal Location? Origin(int position)
        => Held.Any(edit => Written(edit).Contains(position))
            ? Copies.Where(copy => copy.Written.Contains(position))
                .Select(copy => Location.Create(copy.Source.SourceTree!, new TextSpan(copy.Source.SourceSpan.Start + position - copy.Written.Start, 0))).FirstOrDefault()
            : Location.Create(Source, new TextSpan(position - Held.TakeWhile(edit => Written(edit).End <= position).Sum(Growth), 0));

    private static int Growth(Edit edit) => edit.Text.Length + edit.Operands.Sum(static operand => operand.SourceSpan.Length - 1) - edit.Target.SourceSpan.Length;
}

internal sealed record Site(Draft Draft, Edit Edit, ImmutableArray<(SyntaxNode Held, SyntaxNode Written)> Path, SemanticModel? Bound) {
    private SemanticModel Model => Draft.Model;

    internal Cost Replaced
        => Edit.Text is ""
            ? Path[0].Held.ChildNodes().Where(node => Edit.Target.SourceSpan.Contains(node.Span))
                .Aggregate(default(Cost), (sum, node) => sum + Cost.Of(node, Model, [], Draft.Token))
            : Cost.Of(Path[0].Held, Model, [], Draft.Token) with { Depth = Draft.Level(Path[0].Held) };

    internal Cost Written
        => Edit.Text is "" || Bound is null
            ? default
            : Cost.Of(Path[0].Written, Bound, [.. Edit.Members.OfType<ITypeSymbol>().SelectMany(static type => Chain(type, static held => held.ContainingType))], Draft.Token)
                with { Depth = Draft.Level(Path[0].Written) };

    internal bool Binds
        => Bound is not { } bound
        || ((Edit.Text is "" || (Converts(bound) && Names(bound) && bound.GetOperation(Path[0].Written, Draft.Token)?.DescendantsAndSelf()
            .Any(static operation => operation is IInvalidOperation || operation.Type is IErrorTypeSymbol) is not true))
            && Path.Skip(Edit.Text is "" ? 0 : 1).All(pair => Keeps(pair.Held, pair.Written, bound)));

    // --- [PLACEMENT]

    internal static Site? Of(Draft draft, Edit edit) {
        ImmutableArray<(SyntaxNode Held, SyntaxNode Written)> path = edit.Text is "" ? Without(draft, edit.Target.SourceSpan) : With(draft, edit);
        int container = path.Select(static (pair, index) => Speculates(pair.Held) && Speculates(pair.Written) ? index : -1).DefaultIfEmpty(-1).Max();
        return path.IsEmpty ? null : new(
            draft, edit, container < 0 ? path : [.. path.Take(container + 1)],
            container < 0 && edit.Text is "" ? null
                : (container < 0 ? null : Speculated(draft.Model, path[container].Held.SpanStart, path[container].Written))
                    ?? draft.Bound);
    }

    private static ImmutableArray<(SyntaxNode Held, SyntaxNode Written)> With(Draft draft, Edit edit)
        => Whole(draft.Source, edit.Target.SourceSpan, draft.Token) is { } held && Whole(draft.Edited, draft.Written(edit), draft.Token) is { } written
            && draft.Intact(edit)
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

    internal static SyntaxNode? Whole(SyntaxTree tree, TextSpan span, CancellationToken token)
        => tree.GetRoot(token).FindNode(span, getInnermostNodeForTie: true).AncestorsAndSelf().TakeWhile(node => node.Span == span).LastOrDefault();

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
        return names.All(name => name.Symbol is not IErrorTypeSymbol && (name.Origin is { } origin
            ? Alike(Named(origin), name.Symbol) || Edit.Rebound.Any(member => Same(member, name.Symbol))
            : name.Symbol is not null || bound.GetOperation(name.Name.Parent!, Draft.Token) is INameOfOperation))
            && Edit.Members.All(member => names.Any(name => name.Origin is null && name.Symbol is { } resolved && (member switch {
                IParameterSymbol parameter when resolved is IParameterSymbol target
                    => Same(parameter, target) || (name.Name.Parent is not NameColonSyntax && parameter.Ordinal == target.Ordinal
                        && target.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.AnonymousFunction }),
                { IsDefinition: true } => Same(member, resolved) || Alike(member, resolved),
                _ => Alike(member, resolved),
            })));
    }

    private ISymbol? Named(Location origin)
        => Draft.Read(origin.SourceTree!) is var model
            && origin.SourceTree!.GetRoot(Draft.Token).FindToken(origin.SourceSpan.Start).Parent is { } node
            ? node is SimpleNameSyntax ? model.GetSymbolInfo(node, Draft.Token).Symbol : model.GetDeclaredSymbol(node, Draft.Token)
            : null;

    private bool Alike(ISymbol? held, ISymbol? bound)
        => (held, bound) switch {
            (IErrorTypeSymbol, _) or (_, IErrorTypeSymbol) => false,
            _ when SymbolEqualityComparer.Default.Equals(held, bound) => true,
            (IMethodSymbol { ReducedFrom: not null } method, _) => Alike(method.GetConstructedReducedFrom(), bound),
            (_, IMethodSymbol { ReducedFrom: not null } method) => Alike(held, method.GetConstructedReducedFrom()),
            (IArrayTypeSymbol before, IArrayTypeSymbol after) => before.Rank == after.Rank && Alike(before.ElementType, after.ElementType),
            (IPointerTypeSymbol before, IPointerTypeSymbol after) => Alike(before.PointedAtType, after.PointedAtType),
            ( { } before, { } after) when before.Kind == after.Kind || (before, after) is (IRangeVariableSymbol, IParameterSymbol)
                => after.Locations.Where(static location => location.IsInSource)
                    .Select(location => location.SourceTree == Draft.Edited ? Draft.Origin(location.SourceSpan.Start) : location)
                    .Any(origin => origin is not null
                        && before.Locations.Any(declared => declared.SourceTree == origin.SourceTree && declared.SourceSpan.Start == origin.SourceSpan.Start))
                && (before, after) switch {
                    (IMethodSymbol left, IMethodSymbol right) => Arguments(left.TypeArguments, right.TypeArguments) && Alike(left.ContainingType, right.ContainingType),
                    (INamedTypeSymbol left, INamedTypeSymbol right) => Arguments(left.TypeArguments, right.TypeArguments) && Alike(left.ContainingType, right.ContainingType),
                    (IFieldSymbol or IPropertySymbol or IEventSymbol, _) => Alike(before.ContainingType, after.ContainingType),
                    _ => true,
                },
            _ => false,
        };

    private bool Arguments(ImmutableArray<ITypeSymbol> left, ImmutableArray<ITypeSymbol> right)
        => left.Length == right.Length && left.Zip(right, Alike).All(static same => same);

    private bool Typed(SyntaxNode held, SyntaxNode written, SemanticModel bound)
        => Alike(Model.GetTypeInfo(held, Draft.Token).ConvertedType, bound.GetTypeInfo(written, Draft.Token).ConvertedType);

    private static ExpressionSyntax? Expression(SyntaxNode node)
        => node.DescendantNodesAndSelf().TakeWhile(held => held.Span == node.Span).OfType<ExpressionSyntax>().FirstOrDefault();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Edits {
    private static readonly SymbolDisplayFormat s_written
        = SymbolDisplayFormat.MinimallyQualifiedFormat.AddMiscellaneousOptions(SymbolDisplayMiscellaneousOptions.EscapeKeywordIdentifiers);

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
                (IdentifierNameSyntax, ITypeParameterSymbol type) when member is IMethodSymbol method && Same(type.ContainingSymbol, method)
                    => Replace(node, $"{method.TypeArguments[type.Ordinal]}"),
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
        => new(
            Location.Create(target.SyntaxTree, Separated(target is AttributeSyntax { Parent: AttributeListSyntax { Attributes.Count: 1 } list } ? list : target, token)),
            "",
            []);

    internal static Edit Space(SyntaxToken before, string whitespace)
        => string.IsNullOrWhiteSpace(whitespace)
            ? new(Location.Create(before.SyntaxTree!, TextSpan.FromBounds(before.GetPreviousToken().Span.End, before.SpanStart)), whitespace, [])
            : throw new ArgumentException("A spacing edit writes whitespace alone", nameof(whitespace));

    internal static Edit Comma(SyntaxToken tail)
        => tail.IsKind(SyntaxKind.CommaToken) ? new(tail.GetLocation(), "", []) : new(Location.Create(tail.SyntaxTree!, new TextSpan(tail.Span.End, 0)), ",", []);

    private static TextSpan Separated(SyntaxNode target, CancellationToken token) {
        (SyntaxToken first, SyntaxToken last) = (target.GetFirstToken(), target.GetLastToken());
        (SyntaxToken previous, SyntaxToken next) = (first.GetPreviousToken(), last.GetNextToken());
        bool Separates(SyntaxToken mark) => mark.IsKind(SyntaxKind.CommaToken) && mark.Parent == target.Parent;
        return Separates(next)
            ? TextChanges.Cleared(first, next, token)
            : Separates(previous) ? TextSpan.FromBounds(previous.SpanStart, last.Span.End) : TextChanges.Cleared(first, last, token);
    }

    // --- [REPORTS]

    internal static Diagnostic With(
        this DiagnosticDescriptor rule, Location site, SemanticModel model, ImmutableArray<Edit> edits, CancellationToken token, params ImmutableArray<object?> arguments)
        => Proposed(rule, site, model, edits, arguments, token) switch {
            ( { } fixedFinding, _) => fixedFinding,
            (_, { } reason) => Diagnostic.Create(rule, site, ImmutableDictionary<string, string?>.Empty.Add(nameof(Refusal), reason.ToString()), [.. arguments]),
            _ => Diagnostic.Create(rule, site, [.. arguments]),
        };

    internal static Diagnostic? Fitted(
        this DiagnosticDescriptor rule, Location site, SemanticModel model, ImmutableArray<Edit> edits, CancellationToken token, params ImmutableArray<object?> arguments)
        => Proposed(rule, site, model, edits, arguments, token).Finding;

    private enum Refusal {
        Overlap,
        Trivia,
        Syntax,
        Placement,
        Budget,
        Binding,
    }

    private static (Diagnostic? Finding, Refusal? Reason) Proposed(
        DiagnosticDescriptor rule, Location site, SemanticModel model, ImmutableArray<Edit> edits, ImmutableArray<object?> arguments, CancellationToken token) {
        if (edits.IsEmpty) return default;

        ImmutableArray<Edit> typed = [.. edits.Select(edit => Typed(edit, model))];
        ImmutableArray<Edit> flat = [.. typed.Where(edit => !Inner(edit, typed)).Select(edit => Flattened(edit, typed))];
        return Refused(flat, model, token) is { } reason
            ? (null, reason)
            : (Diagnostic.Create(rule, site, TextChanges.Located(flat), TextChanges.Stored(flat), [.. arguments]), null);
    }

    private static bool Inner(Edit edit, ImmutableArray<Edit> edits) => edits.Any(outer => outer != edit && outer.Operands.Any(operand => TextChanges.Holds(operand, edit.Target)));

    private static Edit Flattened(Edit edit, ImmutableArray<Edit> edits)
        => edit.Operands.IsEmpty || edits.Length is 1 ? edit
            : edit.Operands.Select(operand => Spliced(operand, edits.Remove(edit))).ToImmutableArray() is var spliced
            ? edit with {
                Text = string.Concat(edit.Text.Split(Edit.Operand).Zip(spliced.Select(static piece => piece.Text).Append(""), static (literal, piece) => literal + piece)),
                Operands = [.. spliced.SelectMany(static piece => piece.Operands)],
                Members = [.. edit.Members, .. spliced.SelectMany(static piece => piece.Members)],
                Rebound = [.. edit.Rebound, .. spliced.SelectMany(static piece => piece.Rebound)],
            }
            : edit;

    private static (string Text, ImmutableArray<Location> Operands, ImmutableArray<ISymbol> Members, ImmutableArray<ISymbol> Rebound) Spliced(
        Location operand, ImmutableArray<Edit> edits) {
        ImmutableArray<Edit> inside = [.. edits.Where(edit => TextChanges.Holds(operand, edit.Target))];
        ImmutableArray<Edit> outermost = [
            .. inside.Where(edit => !Inner(edit, inside) && !inside.Any(other => other != edit && TextChanges.Holds(other.Target, edit.Target)))
                .OrderBy(static edit => edit.Target.SourceSpan.Start),
        ];
        ImmutableArray<Edit> flat = [.. outermost.Select(edit => Flattened(edit, inside))];
        ImmutableArray<int> bounds = [
            operand.SourceSpan.Start,
            .. flat.SelectMany(static edit => new[] { edit.Target.SourceSpan.Start, edit.Target.SourceSpan.End }),
            operand.SourceSpan.End,
        ];
        ImmutableArray<Location> kept = [
            .. Enumerable.Range(0, flat.Length + 1).Select(index => Location.Create(operand.SourceTree!, TextSpan.FromBounds(bounds[2 * index], bounds[2 * index + 1]))),
        ];
        return (
            string.Concat(kept.Zip(flat.Select(static edit => edit.Text).Append(""), static (piece, text) => (piece.SourceSpan.IsEmpty ? "" : Edit.Operand.ToString()) + text)),
            [.. kept.Zip(flat.Select(static edit => edit.Operands).Append([]), static (piece, operands) => piece.SourceSpan.IsEmpty ? operands : operands.Insert(0, piece))
                .SelectMany(static held => held)],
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

    private static Refusal? Refused(ImmutableArray<Edit> edits, SemanticModel model, CancellationToken token) {
        if (edits.IsEmpty || edits.Select(static edit => edit.Target).ToImmutableHashSet().Count != edits.Length
            || edits.Any(edit => Overlaps(edit, edits))) return Refusal.Overlap;
        if (edits.Any(edit => Uncomments(edit, edits, token))) return Refusal.Trivia;
        if (edits.All(edit => Laid(edit, token))) return null;

        ImmutableArray<Draft> drafts = [.. edits.GroupBy(static edit => edit.Target.SourceTree!, (tree, held) => new Draft(tree, [.. held], model, token))];
        if (drafts.Any(static draft => !draft.Parses)) return Refusal.Syntax;

        ImmutableArray<Site?> sites = [
            .. from draft in drafts
               from edit in draft.Held
               where !Laid(edit, token)
               select Site.Of(draft, edit),
        ];
        if (sites.Any(static site => site is null)) return Refusal.Placement;

        ImmutableArray<Site> placed = [.. sites.OfType<Site>()];
        Cost written = placed.Aggregate(default(Cost), static (sum, site) => sum + site.Written);
        Cost replaced = placed.Aggregate(default(Cost), static (sum, site) => sum + site.Replaced);
        return !written.Within(replaced) ? Refusal.Budget : placed.All(static site => site.Binds) ? null : Refusal.Binding;
    }

    private static bool Overlaps(Edit edit, ImmutableArray<Edit> edits)
        => edits.Any(other => other != edit && (TextChanges.Meets(edit.Target, other.Target) || other.Operands.Any(operand => TextChanges.Holds(operand, edit.Target))));

    private static bool Uncomments(Edit edit, ImmutableArray<Edit> edits, CancellationToken token)
        => edit.Target.SourceTree!.GetRoot(token).DescendantTrivia(edit.Target.SourceSpan).Any(trivia =>
            trivia.Kind() is not (SyntaxKind.WhitespaceTrivia or SyntaxKind.EndOfLineTrivia) && edit.Target.SourceSpan.OverlapsWith(trivia.Span)
            && !edits.Any(held => held.Operands.Any(operand => operand.SourceTree == edit.Target.SourceTree && operand.SourceSpan.Contains(trivia.Span))));

    private static bool Laid(Edit edit, CancellationToken token)
        => edit.Operands.IsEmpty && (edit.Text + edit.Target.SourceTree!.GetText(token).ToString(edit.Target.SourceSpan))
            .All(static mark => mark is ',' || char.IsWhiteSpace(mark));
}
