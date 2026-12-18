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

    public void AppendFormatted(SyntaxNode operand) => AppendOperand(operand.GetLocation());

    public void AppendFormatted(IOperation operand) => AppendOperand(operand.Syntax.GetLocation());

    public void AppendFormatted(SyntaxToken token) => AppendOperand(token.GetLocation());

    public void AppendFormatted(Location operand) => AppendOperand(operand);

    public void AppendFormatted(IArgumentOperation argument) => AppendArgument(argument, argument.Parameter);

    public void AppendFormatted((IArgumentOperation Argument, IParameterSymbol Target) pair) => AppendArgument(pair.Argument, pair.Target);

    public void AppendFormatted(ITypeSymbol type) {
        _text.Append(Edit.Type);
        _types.Add(type);
    }

    public void AppendFormatted(IEnumerable<IArgumentOperation> items, string? format) => Join(items, format, static (rewrite, item) => rewrite.AppendFormatted(item));

    public void AppendFormatted(IEnumerable<(IArgumentOperation Argument, IParameterSymbol Target)> items, string? format)
        => Join(items, format, static (rewrite, item) => rewrite.AppendFormatted(item));

    public void AppendFormatted(IEnumerable<ITypeSymbol> items, string? format) => Join(items, format, static (rewrite, item) => rewrite.AppendFormatted(item));

    public void AppendFormatted(IEnumerable<ISymbol> items, string? format) => Join(items, format, static (rewrite, item) => rewrite.AppendFormatted(item));

    public void AppendFormatted(IEnumerable<IOperation> items, string? format) => Join(items, format, static (rewrite, item) => rewrite.AppendFormatted(item));

    public void AppendFormatted(IEnumerable<SyntaxNode> items, string? format) => Join(items, format, static (rewrite, item) => rewrite.AppendFormatted(item));

    public void AppendFormatted(ISymbol member) => AppendName(member);

    private delegate void Appender<in T>(Rewrite rewrite, T item);

    private void Join<T>(IEnumerable<T> items, string? separator, Appender<T> append) {
        using IEnumerator<T> values = items.GetEnumerator();
        if (!values.MoveNext()) return;

        append(this, values.Current);
        string? delimiter = separator is [.., var last] && last is not '.' && char.GetUnicodeCategory(last) is not UnicodeCategory.OpenPunctuation ? separator + " " : separator;
        while (values.MoveNext()) {
            _text.Append(delimiter);
            append(this, values.Current);
        }
    }

    internal Edit ToEdit(Location target) => new(target, _text.ToString(), _operands.ToImmutable()) { Members = _members.ToImmutable(), Types = _types.ToImmutable() };

    private void AppendOperand(Location operand) {
        _text.Append(Edit.Operand);
        _operands.Add(operand);
    }

    private void AppendArgument(IArgumentOperation argument, IParameterSymbol? target) {
        if (argument.Syntax is not ArgumentSyntax { NameColon: { } name } syntax || target is null || IsSame(argument.Parameter, target)) {
            AppendOperand(argument.Syntax is ArgumentSyntax ? argument.Syntax.GetLocation() : argument.Value.Syntax.GetLocation());
            return;
        }

        AppendName(target);
        AppendOperand(Location.Create(syntax.SyntaxTree, TextSpan.FromBounds(name.Name.Span.End, syntax.Span.End)));
    }

    internal static string Identifier(ISymbol member) => SyntaxFacts.GetKeywordKind(member.Name) is SyntaxKind.None ? member.Name : "@" + member.Name;

    private void AppendName(ISymbol member) {
        _text.Append(Identifier(member));
        _members.Add(member);
    }
}

internal readonly record struct Cost(int Lines, int Casts, int Parentheses, int TypeArguments, int Declarations, int Types, int Depth) {
    internal static Cost Of(SyntaxNode node, SemanticModel model, ImmutableArray<ITypeSymbol> exempt, CancellationToken token) {
        FileLinePositionSpan lines = node.SyntaxTree.GetLineSpan(node.Span, token);
        ImmutableArray<SyntaxNode> nodes = [.. node.DescendantNodesAndSelf()];
        ILookup<bool, SimpleNameSyntax> names = nodes.OfType<SimpleNameSyntax>().Where(static name => !name.IsVar)
            .Select(name => (Name: name, Type: model.GetSymbolInfo(name, token).Symbol as ITypeSymbol))
            .Where(static row => row.Type is not null)
            .ToLookup(row => exempt.Contains(row.Type!, DeclarationComparer.s_shared), static row => row.Name);
        return new(
            lines.EndLinePosition.Line - lines.StartLinePosition.Line + 1,
            nodes.Count(static descendant => descendant is CastExpressionSyntax),
            nodes.Count(static descendant => descendant is ParenthesizedExpressionSyntax or ParenthesizedPatternSyntax),
            nodes.OfType<TypeArgumentListSyntax>().Where(list => list.Parent is not SimpleNameSyntax parent || !names[true].Contains(parent))
                .Sum(static list => list.Arguments.Count),
            node.DescendantTokens().Count(static token => token.IsKind(SyntaxKind.IdentifierToken) && token.Parent is not SimpleNameSyntax),
            names[false].Count(),
            Depth: 0);
    }

    public static Cost operator +(Cost left, Cost right)
        => new(
            left.Lines + right.Lines, left.Casts + right.Casts, left.Parentheses + right.Parentheses, left.TypeArguments + right.TypeArguments,
            left.Declarations + right.Declarations, left.Types + right.Types, Math.Max(left.Depth, right.Depth));

    internal bool IsWithin(Cost limit)
        => Lines <= limit.Lines && Casts <= limit.Casts && Parentheses <= limit.Parentheses && TypeArguments <= limit.TypeArguments
            && Declarations <= limit.Declarations && Types <= limit.Types && Depth <= Math.Max(Taraz.Depth.Limit, limit.Depth);
}

internal sealed class Draft(SyntaxTree source, ImmutableArray<Edit> edits, SemanticModel model, CancellationToken token) {
    internal SyntaxTree Source { get; } = source;

    internal ImmutableArray<Edit> Edits { get; } = [.. edits.OrderBy(static edit => edit.Target.SourceSpan)];

    internal CancellationToken Token { get; } = token;

    internal SyntaxTree Edited { get; } = source.WithChangedText(source.GetText(token).WithChanges(TextChanges.ToTextChanges(source, edits, token)));

    internal SemanticModel Model => ModelOf(Source);

    internal SemanticModel EditedModel => field ??= model.Compilation.ReplaceSyntaxTree(Source, Edited).GetSemanticModel(Edited);

    private readonly Dictionary<SyntaxTree, SemanticModel> _models = new() { [model.SyntaxTree] = model };

    internal SemanticModel ModelOf(SyntaxTree tree) => _models.TryGetValue(tree, out SemanticModel? treeModel) ? treeModel : _models[tree] = model.Compilation.GetSemanticModel(tree);

    private readonly Dictionary<SyntaxNode, int> _depths = [];

    internal int DepthOf(SyntaxNode node)
        => node.FirstAncestorOrSelf<MemberDeclarationSyntax>() is not { } member ? 0
            : _depths.TryGetValue(member, out int depth) ? depth : _depths[member] = Depth.Of(member);

    internal bool HasNewError
        => Edited.GetDiagnostics(Token).Any(error => error.Severity is DiagnosticSeverity.Error
            && (Origin(error.Location.SourceSpan.Start) is not { } origin || origin.SourceTree != Source || !Source.GetDiagnostics(Token)
                .Any(previous => string.Equals(previous.Id, error.Id, StringComparison.Ordinal) && previous.Location.SourceSpan.Start == origin.SourceSpan.Start)));

    internal int EditedPosition(int position) => position + Edits.TakeWhile(edit => edit.Target.SourceSpan.End <= position).Sum(Growth);

    internal TextSpan EditedSpan(Edit edit) => new(edit.Target.SourceSpan.Start + Edits.TakeWhile(other => other.Target != edit.Target).Sum(Growth), edit.Target.SourceSpan.Length + Growth(edit));

    private ImmutableArray<(Location Source, TextSpan Edited)> Copies => field.IsDefault ? field = [.. Edits.SelectMany(CopiesOf)] : field;

    private IEnumerable<(Location Source, TextSpan Edited)> CopiesOf(Edit edit) {
        int offset = EditedSpan(edit).Start;
        int index = 0;
        foreach (char character in edit.Text) {
            if (character is Edit.Operand) {
                Location operand = edit.Operands[index++];
                yield return (operand, new(offset, operand.SourceSpan.Length));
                offset += operand.SourceSpan.Length;
            } else offset++;
        }
    }

    internal bool HasWholeOperands(Edit edit)
        => Copies.Where(copy => EditedSpan(edit).Contains(copy.Edited)).All(copy =>
            Site.NodeAt(copy.Source.SourceTree!, copy.Source.SourceSpan, Token) is null || Site.NodeAt(Edited, copy.Edited, Token) is not null);

    internal Location? Origin(int position)
        => Edits.Any(edit => EditedSpan(edit).Contains(position))
            ? Copies.Where(copy => copy.Edited.Contains(position))
                .Select(copy => Location.Create(copy.Source.SourceTree!, new TextSpan(copy.Source.SourceSpan.Start + position - copy.Edited.Start, 0))).FirstOrDefault()
            : Location.Create(Source, new TextSpan(position - Edits.TakeWhile(edit => EditedSpan(edit).End <= position).Sum(Growth), 0));

    private static int Growth(Edit edit) => edit.Text.Length + edit.Operands.Sum(static operand => operand.SourceSpan.Length - 1) - edit.Target.SourceSpan.Length;
}

internal sealed record Site(Draft Draft, Edit Edit, ImmutableArray<(SyntaxNode Before, SyntaxNode After)> Path, SemanticModel? EditedModel) {
    private SemanticModel Model => Draft.Model;

    internal Cost CostBefore
        => Edit.Text is ""
            ? Path[0].Before.ChildNodes().Where(node => Edit.Target.SourceSpan.Contains(node.Span))
                .Aggregate(default(Cost), (sum, node) => sum + Cost.Of(node, Model, [], Draft.Token))
            : Cost.Of(Path[0].Before, Model, [], Draft.Token) with { Depth = Draft.DepthOf(Path[0].Before) };

    internal Cost CostAfter
        => Edit.Text is "" || EditedModel is null
            ? default
            : Cost.Of(Path[0].After, EditedModel, [.. Edit.Members.OfType<ITypeSymbol>().SelectMany(static type => Iterate(type, static nested => nested.ContainingType))], Draft.Token)
                with { Depth = Draft.DepthOf(Path[0].After) };

    internal bool KeepsMeaning
        => EditedModel is not { } edited
        || ((Edit.Text is "" || (KeepsConversion(edited) && KeepsNames(edited) && edited.GetOperation(Path[0].After, Draft.Token)?.DescendantsAndSelf()
            .Any(static operation => operation is IInvalidOperation || operation.Type is IErrorTypeSymbol) is not true))
            && Path.Skip(Edit.Text is "" ? 0 : 1).All(pair => KeepsBinding(pair.Before, pair.After, edited)));

    // --- [PLACEMENT]

    internal static Site? Of(Draft draft, Edit edit) {
        ImmutableArray<(SyntaxNode Before, SyntaxNode After)> path = edit.Text is "" ? RemovalPath(draft, edit.Target.SourceSpan) : ReplacementPath(draft, edit);
        int container = path.Select(static (pair, index) => CanSpeculate(pair.Before) && CanSpeculate(pair.After) ? index : -1).DefaultIfEmpty(-1).Max();
        return path.IsEmpty ? null : new(
            draft, edit, container < 0 ? path : [.. path.Take(container + 1)],
            container < 0 && edit.Text is "" ? null
                : (container < 0 ? null : SpeculativeModel(draft.Model, path[container].Before.SpanStart, path[container].After))
                    ?? draft.EditedModel);
    }

    private static ImmutableArray<(SyntaxNode Before, SyntaxNode After)> ReplacementPath(Draft draft, Edit edit)
        => NodeAt(draft.Source, edit.Target.SourceSpan, draft.Token) is { } before && NodeAt(draft.Edited, draft.EditedSpan(edit), draft.Token) is { } after
            && draft.HasWholeOperands(edit)
            && before.Ancestors().Select(static node => node.RawKind).SequenceEqual(after.Ancestors().Select(static node => node.RawKind))
            ? [.. before.AncestorsAndSelf().Zip(after.AncestorsAndSelf(), static (left, right) => (left, right))]
            : [];

    private static ImmutableArray<(SyntaxNode Before, SyntaxNode After)> RemovalPath(Draft draft, TextSpan target) {
        SyntaxNode root = draft.Source.GetRoot(draft.Token);
        SyntaxNode parent = root.FindNode(target).AncestorsAndSelf().FirstOrDefault(node => !target.Contains(node.Span)) ?? root;
        SyntaxToken last = parent.GetLastToken(includeZeroWidth: true);
        SyntaxToken anchor = target.Contains(last.Span) ? root.FindToken(target.Start).GetPreviousToken() : last;
        return anchor.Parent is { } before && draft.Edited.GetRoot(draft.Token).FindToken(draft.EditedPosition(anchor.SpanStart)).Parent is { } after
            && before.AncestorsAndSelf().Select(static node => node.RawKind).SequenceEqual(after.AncestorsAndSelf().Select(static node => node.RawKind))
            ? [.. before.AncestorsAndSelf().Zip(after.AncestorsAndSelf(), static (left, right) => (left, right)).SkipWhile(pair => pair.left != parent)]
            : [];
    }

    internal static SyntaxNode? NodeAt(SyntaxTree tree, TextSpan span, CancellationToken token)
        => tree.GetRoot(token).FindNode(span, getInnermostNodeForTie: true).AncestorsAndSelf().TakeWhile(node => node.Span == span).LastOrDefault();

    // --- [BINDING]

    private static bool CanSpeculate(SyntaxNode node)
        => node is (StatementSyntax and not BlockSyntax) or ArrowExpressionClauseSyntax or EqualsValueClauseSyntax or ConstructorInitializerSyntax or AttributeSyntax;

    private static SemanticModel? SpeculativeModel(SemanticModel model, int position, SyntaxNode after)
        => after switch {
            StatementSyntax statement when model.TryGetSpeculativeSemanticModel(position, statement, out SemanticModel? speculative) => speculative,
            ArrowExpressionClauseSyntax body when model.TryGetSpeculativeSemanticModel(position, body, out SemanticModel? speculative) => speculative,
            EqualsValueClauseSyntax value when model.TryGetSpeculativeSemanticModel(position, value, out SemanticModel? speculative) => speculative,
            ConstructorInitializerSyntax initializer when model.TryGetSpeculativeSemanticModel(position, initializer, out SemanticModel? speculative) => speculative,
            AttributeSyntax attribute when model.TryGetSpeculativeSemanticModel(position, attribute, out SemanticModel? speculative) => speculative,
            _ => null,
        };

    private bool KeepsConversion(SemanticModel edited)
        => FirstExpression(Path[0].Before) is not { } before || FirstExpression(Path[0].After) is not { } after
        || Model.GetOperation(before, Draft.Token)?.Parent is IExpressionStatementOperation
        || Model.GetTypeInfo(before, Draft.Token).ConvertedType is { SpecialType: SpecialType.System_Void }
        || (HasSameType(before, after, edited) && (edited.GetTypeInfo(after, Draft.Token).ConvertedType is null || edited.GetConversion(after, Draft.Token).IsImplicit));

    private bool KeepsBinding(SyntaxNode before, SyntaxNode after, SemanticModel edited)
        => before is not ExpressionSyntax
        || ((before is AnonymousFunctionExpressionSyntax || IsSameSymbol(Model.GetSymbolInfo(before, Draft.Token).Symbol, edited.GetSymbolInfo(after, Draft.Token).Symbol))
            && HasSameType(before, after, edited));

    private bool KeepsNames(SemanticModel edited) {
        ImmutableArray<(SimpleNameSyntax Name, ISymbol? Symbol, Location? Origin)> names = [
            .. Path[0].After.DescendantNodesAndSelf().OfType<SimpleNameSyntax>()
                .Select(name => (name, edited.GetSymbolInfo(name, Draft.Token).Symbol, Draft.Origin(name.SpanStart))),
        ];
        return names.All(name => name.Symbol is not IErrorTypeSymbol && (name.Origin is { } origin
            ? IsSameSymbol(SymbolAt(origin), name.Symbol) || Edit.Rebound.Any(member => IsSame(member, name.Symbol))
            : name.Symbol is not null || edited.GetOperation(name.Name.Parent!, Draft.Token) is INameOfOperation))
            && Edit.Members.All(member => names.Any(name => name.Origin is null && name.Symbol is { } symbol && (member switch {
                IParameterSymbol parameter when symbol is IParameterSymbol target
                    => IsSame(parameter, target) || (name.Name.Parent is not NameColonSyntax && parameter.Ordinal == target.Ordinal
                        && target.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.AnonymousFunction }),
                { IsDefinition: true } => IsSame(member, symbol) || IsSameSymbol(member, symbol),
                _ => IsSameSymbol(member, symbol),
            })));
    }

    private ISymbol? SymbolAt(Location origin)
        => Draft.ModelOf(origin.SourceTree!) is var model
            && origin.SourceTree!.GetRoot(Draft.Token).FindToken(origin.SourceSpan.Start).Parent is { } node
            ? node is SimpleNameSyntax ? model.GetSymbolInfo(node, Draft.Token).Symbol : model.GetDeclaredSymbol(node, Draft.Token)
            : null;

    private bool IsSameSymbol(ISymbol? original, ISymbol? rewritten)
        => (original, rewritten) switch {
            (IErrorTypeSymbol, _) or (_, IErrorTypeSymbol) => false,
            _ when SymbolEqualityComparer.Default.Equals(original, rewritten) => true,
            (IMethodSymbol { ReducedFrom: not null } method, _) => IsSameSymbol(method.GetConstructedReducedFrom(), rewritten),
            (_, IMethodSymbol { ReducedFrom: not null } method) => IsSameSymbol(original, method.GetConstructedReducedFrom()),
            (IArrayTypeSymbol before, IArrayTypeSymbol after) => before.Rank == after.Rank && IsSameSymbol(before.ElementType, after.ElementType),
            (IPointerTypeSymbol before, IPointerTypeSymbol after) => IsSameSymbol(before.PointedAtType, after.PointedAtType),
            ( { } before, { } after) when before.Kind == after.Kind || (before, after) is (IRangeVariableSymbol, IParameterSymbol)
                => after.Locations.Where(static location => location.IsInSource)
                    .Select(location => location.SourceTree == Draft.Edited ? Draft.Origin(location.SourceSpan.Start) : location)
                    .Any(origin => origin is not null
                        && before.Locations.Any(location => location.SourceTree == origin.SourceTree && location.SourceSpan.Start == origin.SourceSpan.Start))
                && (before, after) switch {
                    (IMethodSymbol left, IMethodSymbol right) => AreSameTypes(left.TypeArguments, right.TypeArguments) && IsSameSymbol(left.ContainingType, right.ContainingType),
                    (INamedTypeSymbol left, INamedTypeSymbol right) => AreSameTypes(left.TypeArguments, right.TypeArguments) && IsSameSymbol(left.ContainingType, right.ContainingType),
                    (IFieldSymbol or IPropertySymbol or IEventSymbol, _) => IsSameSymbol(before.ContainingType, after.ContainingType),
                    _ => true,
                },
            _ => false,
        };

    private bool AreSameTypes(ImmutableArray<ITypeSymbol> left, ImmutableArray<ITypeSymbol> right) => left.Length == right.Length && left.Zip(right, IsSameSymbol).All(static same => same);

    private bool HasSameType(SyntaxNode before, SyntaxNode after, SemanticModel edited)
        => IsSameSymbol(Model.GetTypeInfo(before, Draft.Token).ConvertedType, edited.GetTypeInfo(after, Draft.Token).ConvertedType);

    private static ExpressionSyntax? FirstExpression(SyntaxNode node)
        => node.DescendantNodesAndSelf().TakeWhile(descendant => descendant.Span == node.Span).OfType<ExpressionSyntax>().FirstOrDefault();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Edits {
    private static readonly SymbolDisplayFormat s_escapedFormat
        = SymbolDisplayFormat.MinimallyQualifiedFormat.AddMiscellaneousOptions(SymbolDisplayMiscellaneousOptions.EscapeKeywordIdentifiers);

    // --- [EDITS]

    internal static Edit Replace(SyntaxNode target, Rewrite rewrite) => rewrite.ToEdit(target.GetLocation());

    internal static ImmutableArray<Edit> Fold(SyntaxNode site, IOperation read, SyntaxNode body, SemanticModel model, CancellationToken token) {
        (ISymbol? member, IOperation? instance, ImmutableArray<IArgumentOperation> arguments) = read switch {
            IInvocationOperation call => (call.TargetMethod, call.Instance, call.Arguments),
            IMemberReferenceOperation reference => (reference.Member, reference.Instance, ImmutableArray<IArgumentOperation>.Empty),
            _ => (null, null, []),
        };
        IOperation? receiver = instance is null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } ? null : instance;
        Edit? Substitute(SyntaxNode node)
            => (node, model.GetSymbolInfo(node, token).Symbol) switch {
                (ThisExpressionSyntax, _) when receiver is { } target => Replace(node, $"{target}"),
                (IdentifierNameSyntax, IParameterSymbol parameter) when IsSame(parameter.ContainingSymbol, member) => read is IMethodReferenceOperation
                    ? Replace(node, $"{parameter}")
                    : arguments.FirstOrDefault(argument => argument.Parameter?.Ordinal == parameter.Ordinal) is { Value: var value } ? Replace(node, $"{value}") : null,
                (IdentifierNameSyntax, ITypeParameterSymbol type) when member is IMethodSymbol method && IsSame(type.ContainingSymbol, method)
                    => Replace(node, $"{method.TypeArguments[type.Ordinal]}"),
                (SimpleNameSyntax name, { IsStatic: false, Kind: SymbolKind.Field or SymbolKind.Property or SymbolKind.Method or SymbolKind.Event, ContainingType: { } owner })
                    when receiver is { } target && !(name.Parent is MemberAccessExpressionSyntax access && access.Name == name)
                    && name.Parent is not (MemberBindingExpressionSyntax or NameColonSyntax) && InheritsFrom(member?.ContainingType, owner) => Replace(node, $"{target}.{node}"),
                _ => null,
            };
        return [
            (member, read) switch {
                (IMethodSymbol { Parameters: [var only] }, IMethodReferenceOperation) => Replace(site, $"{only} => {body}"),
                (IMethodSymbol { Parameters: var parameters }, IMethodReferenceOperation) => Replace(site, $"({parameters:,}) => {body}"),
                _ => Replace(site, $"{body}"),
            },
            .. body.DescendantNodesAndSelf().Where(static node => node is SimpleNameSyntax or ThisExpressionSyntax).Select(Substitute).OfType<Edit>(),
        ];
    }

    internal static Edit Remove(SyntaxNode target, CancellationToken token)
        => new(
            Location.Create(target.SyntaxTree, SpanWithSeparator(target is AttributeSyntax { Parent: AttributeListSyntax { Attributes.Count: 1 } list } ? list : target, token)),
            "",
            []);

    internal static Edit Space(SyntaxToken before, string whitespace)
        => string.IsNullOrWhiteSpace(whitespace)
            ? new(Location.Create(before.SyntaxTree!, TextSpan.FromBounds(before.GetPreviousToken().Span.End, before.SpanStart)), whitespace, [])
            : throw new ArgumentException("A spacing edit writes whitespace alone", nameof(whitespace));

    internal static Edit Comma(SyntaxToken tail)
        => tail.IsKind(SyntaxKind.CommaToken) ? new(tail.GetLocation(), "", []) : new(Location.Create(tail.SyntaxTree!, new TextSpan(tail.Span.End, 0)), ",", []);

    private static TextSpan SpanWithSeparator(SyntaxNode target, CancellationToken token) {
        (SyntaxToken first, SyntaxToken last) = (target.GetFirstToken(), target.GetLastToken());
        (SyntaxToken previous, SyntaxToken next) = (first.GetPreviousToken(), last.GetNextToken());
        bool IsSeparator(SyntaxToken separator) => separator.IsKind(SyntaxKind.CommaToken) && separator.Parent == target.Parent;
        return IsSeparator(next)
            ? TextChanges.RemovalSpan(first, next, token)
            : IsSeparator(previous) ? TextSpan.FromBounds(previous.SpanStart, last.Span.End) : TextChanges.RemovalSpan(first, last, token);
    }

    // --- [REPORTS]

    internal static Diagnostic With(
        this DiagnosticDescriptor rule, Location site, SemanticModel model, ImmutableArray<Edit> edits, CancellationToken token, params ImmutableArray<object?> arguments)
        => Propose(rule, site, model, edits, arguments, token) switch {
            ( { } finding, _) => finding,
            (_, { } reason) => Diagnostic.Create(rule, site, ImmutableDictionary<string, string?>.Empty.Add(nameof(Refusal), reason.ToString()), [.. arguments]),
            _ => Diagnostic.Create(rule, site, [.. arguments]),
        };

    internal static Diagnostic? Fitted(
        this DiagnosticDescriptor rule, Location site, SemanticModel model, ImmutableArray<Edit> edits, CancellationToken token, params ImmutableArray<object?> arguments)
        => Propose(rule, site, model, edits, arguments, token).Finding;

    private enum Refusal {
        Overlap,
        Trivia,
        Syntax,
        Placement,
        Budget,
        Binding,
    }

    private static (Diagnostic? Finding, Refusal? Reason) Propose(
        DiagnosticDescriptor rule, Location site, SemanticModel model, ImmutableArray<Edit> edits, ImmutableArray<object?> arguments, CancellationToken token) {
        if (edits.IsEmpty) return default;

        ImmutableArray<Edit> edited = [.. edits.Select(edit => WriteTypes(edit, model))];
        ImmutableArray<Edit> flat = [.. edited.Where(edit => !IsInsideOperand(edit, edited)).Select(edit => Flatten(edit, edited))];
        return FindRefusal(flat, model, token) is { } reason
            ? (null, reason)
            : (Diagnostic.Create(rule, site, TextChanges.ToLocations(flat), TextChanges.ToProperties(flat), [.. arguments]), null);
    }

    private static bool IsInsideOperand(Edit edit, ImmutableArray<Edit> edits) => edits.Any(outer => outer != edit && outer.Operands.Any(operand => TextChanges.Contains(operand, edit.Target)));

    private static Edit Flatten(Edit edit, ImmutableArray<Edit> edits)
        => edit.Operands.IsEmpty || edits.Length is 1 ? edit
            : edit.Operands.Select(operand => Splice(operand, edits.Remove(edit))).ToImmutableArray() is var spliced
            ? edit with {
                Text = string.Concat(edit.Text.Split(Edit.Operand).Zip(spliced.Select(static row => row.Text).Append(""), static (literal, text) => literal + text)),
                Operands = [.. spliced.SelectMany(static row => row.Operands)],
                Members = [.. edit.Members, .. spliced.SelectMany(static row => row.Members)],
                Rebound = [.. edit.Rebound, .. spliced.SelectMany(static row => row.Rebound)],
            }
            : edit;

    private static (string Text, ImmutableArray<Location> Operands, ImmutableArray<ISymbol> Members, ImmutableArray<ISymbol> Rebound) Splice(
        Location operand, ImmutableArray<Edit> edits) {
        ImmutableArray<Edit> inside = [.. edits.Where(edit => TextChanges.Contains(operand, edit.Target))];
        ImmutableArray<Edit> outermost = [
            .. inside.Where(edit => !IsInsideOperand(edit, inside) && !inside.Any(other => other != edit && TextChanges.Contains(other.Target, edit.Target)))
                .OrderBy(static edit => edit.Target.SourceSpan.Start),
        ];
        ImmutableArray<Edit> flat = [.. outermost.Select(edit => Flatten(edit, inside))];
        ImmutableArray<int> bounds = [
            operand.SourceSpan.Start,
            .. flat.SelectMany(static edit => new[] { edit.Target.SourceSpan.Start, edit.Target.SourceSpan.End }),
            operand.SourceSpan.End,
        ];
        ImmutableArray<Location> gaps = [
            .. Enumerable.Range(0, flat.Length + 1).Select(index => Location.Create(operand.SourceTree!, TextSpan.FromBounds(bounds[2 * index], bounds[2 * index + 1]))),
        ];
        return (
            string.Concat(gaps.Zip(flat.Select(static edit => edit.Text).Append(""), static (gap, text) => (gap.SourceSpan.IsEmpty ? "" : Edit.Operand.ToString()) + text)),
            [.. gaps.Zip(flat.Select(static edit => edit.Operands).Append([]), static (gap, operands) => gap.SourceSpan.IsEmpty ? operands : operands.Insert(0, gap))
                .SelectMany(static operands => operands)],
            [.. flat.SelectMany(static edit => edit.Members)],
            [.. flat.SelectMany(static edit => edit.Rebound)]);
    }

    private static Edit WriteTypes(Edit edit, SemanticModel model)
        => edit.Types.IsEmpty || edit.Target.SourceTree is not { } tree ? edit
            : (tree == model.SyntaxTree ? model : model.Compilation.GetSemanticModel(tree)) is var treeModel
                ? edit with {
                    Text = string.Concat(edit.Text.Split(Edit.Type).Zip(
                        edit.Types.Select(type => type.ToMinimalDisplayString(treeModel, edit.Target.SourceSpan.Start, s_escapedFormat)).Append(""), static (text, type) => text + type)),
                    Members = [.. edit.Members, .. edit.Types.SelectMany(NamedTypes)],
                    Types = [],
                }
                : edit;

    private static IEnumerable<ISymbol> NamedTypes(ITypeSymbol type)
        => type switch {
            IArrayTypeSymbol array => NamedTypes(array.ElementType),
            INamedTypeSymbol { IsTupleType: true, TupleElements: var elements } => elements.SelectMany(static element => NamedTypes(element.Type)),
            INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T, TypeArguments: [var underlying] } => NamedTypes(underlying),
            INamedTypeSymbol { SpecialType: not SpecialType.None } => [],
            INamedTypeSymbol named => named.TypeArguments.SelectMany(NamedTypes).Prepend(named),
            ITypeParameterSymbol => [type],
            _ => [],
        };

    private static Refusal? FindRefusal(ImmutableArray<Edit> edits, SemanticModel model, CancellationToken token) {
        if (edits.IsEmpty || edits.Select(static edit => edit.Target).ToImmutableHashSet().Count != edits.Length
            || edits.Any(edit => OverlapsAnother(edit, edits))) return Refusal.Overlap;
        if (edits.Any(edit => RemovesTrivia(edit, edits, token))) return Refusal.Trivia;
        if (edits.All(edit => IsLayout(edit, token))) return null;

        ImmutableArray<Draft> drafts = [.. edits.GroupBy(static edit => edit.Target.SourceTree!, (tree, changes) => new Draft(tree, [.. changes], model, token))];
        if (drafts.Any(static draft => draft.HasNewError)) return Refusal.Syntax;

        ImmutableArray<Site?> sites = [
            .. from draft in drafts
               from edit in draft.Edits
               where !IsLayout(edit, token)
               select Site.Of(draft, edit),
        ];
        if (sites.Any(static site => site is null)) return Refusal.Placement;

        ImmutableArray<Site> placed = [.. sites.OfType<Site>()];
        Cost after = placed.Aggregate(default(Cost), static (sum, site) => sum + site.CostAfter);
        Cost before = placed.Aggregate(default(Cost), static (sum, site) => sum + site.CostBefore);
        return !after.IsWithin(before) ? Refusal.Budget : placed.All(static site => site.KeepsMeaning) ? null : Refusal.Binding;
    }

    private static bool OverlapsAnother(Edit edit, ImmutableArray<Edit> edits)
        => edits.Any(other => other != edit && (TextChanges.Overlap(edit.Target, other.Target) || other.Operands.Any(operand => TextChanges.Contains(operand, edit.Target))));

    private static bool RemovesTrivia(Edit edit, ImmutableArray<Edit> edits, CancellationToken token)
        => edit.Target.SourceTree!.GetRoot(token).DescendantTrivia(edit.Target.SourceSpan).Any(trivia =>
            trivia.Kind() is not (SyntaxKind.WhitespaceTrivia or SyntaxKind.EndOfLineTrivia) && edit.Target.SourceSpan.OverlapsWith(trivia.Span)
            && !edits.Any(other => other.Operands.Any(operand => operand.SourceTree == edit.Target.SourceTree && operand.SourceSpan.Contains(trivia.Span))));

    private static bool IsLayout(Edit edit, CancellationToken token)
        => edit.Operands.IsEmpty && (edit.Text + edit.Target.SourceTree!.GetText(token).ToString(edit.Target.SourceSpan))
            .All(static character => character is ',' || char.IsWhiteSpace(character));
}
