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

    public void AppendFormatted(SyntaxNode operand) => AppendLocation(operand.GetLocation());

    public void AppendFormatted(IOperation operand) => AppendLocation(operand.Syntax.GetLocation());

    public void AppendFormatted(SyntaxToken token) => AppendLocation(token.GetLocation());

    public void AppendFormatted(Location operand) => AppendLocation(operand);

    public void AppendFormatted(IArgumentOperation argument) => AppendArgument(argument, argument.Parameter);

    public void AppendFormatted((IArgumentOperation Argument, IParameterSymbol Target) pair) => AppendArgument(pair.Argument, pair.Target);

    public void AppendFormatted(ITypeSymbol type) {
        _text.Append(Edit.Type);
        _types.Add(type);
    }

    public void AppendFormatted(ISymbol member) {
        _text.Append(Identifier(member));
        _members.Add(member);
    }

    public void AppendFormatted(IEnumerable<IArgumentOperation> items, string? format)
        => AppendArguments(items.Select(static item => (item, item.Parameter)), format);

    public void AppendFormatted(IEnumerable<(IArgumentOperation Argument, IParameterSymbol Target)> items, string? format)
        => AppendArguments(items.Select(static item => (item.Argument, (IParameterSymbol?)item.Target)), format);

    public void AppendFormatted(IEnumerable<ITypeSymbol> items, string? format) {
        ImmutableArray<ITypeSymbol> types = [.. items];
        _text.Append(string.Join(Delimiter(format), Enumerable.Repeat(Edit.Type.ToString(), types.Length)));
        _types.AddRange(types);
    }

    public void AppendFormatted(IEnumerable<ISymbol> items, string? format) {
        ImmutableArray<ISymbol> members = [.. items];
        _text.Append(string.Join(Delimiter(format), members.Select(Identifier)));
        _members.AddRange(members);
    }

    public void AppendFormatted(IEnumerable<IOperation> items, string? format)
        => AppendLocations(items.Select(static item => item.Syntax.GetLocation()), format);

    public void AppendFormatted(IEnumerable<SyntaxNode> items, string? format)
        => AppendLocations(items.Select(static item => item.GetLocation()), format);

    internal Edit.Replacement ToEdit(Location target)
        => new(target, _text.ToString(), _operands.ToImmutable()) { Members = _members.ToImmutable(), Types = _types.ToImmutable() };

    internal static string Identifier(ISymbol member) => SyntaxFacts.GetKeywordKind(member.Name) is SyntaxKind.None ? member.Name : "@" + member.Name;

    private void AppendLocation(Location operand) {
        _text.Append(Edit.Operand);
        _operands.Add(operand);
    }

    private void AppendLocations(IEnumerable<Location> items, string? format) {
        ImmutableArray<Location> operands = [.. items];
        _text.Append(string.Join(Delimiter(format), Enumerable.Repeat(Edit.Operand.ToString(), operands.Length)));
        _operands.AddRange(operands);
    }

    private void AppendArgument(IArgumentOperation argument, IParameterSymbol? target) {
        (string text, Location operand, ISymbol? member) = FormatArgument(argument, target);
        _text.Append(text);
        _operands.Add(operand);
        if (member is not null) _members.Add(member);
    }

    private void AppendArguments(IEnumerable<(IArgumentOperation Argument, IParameterSymbol? Target)> items, string? format) {
        ImmutableArray<(string Text, Location Operand, ISymbol? Member)> parts = [.. items.Select(static pair => FormatArgument(pair.Argument, pair.Target))];
        _text.Append(string.Join(Delimiter(format), parts.Select(static part => part.Text)));
        _operands.AddRange(parts.Select(static part => part.Operand));
        _members.AddRange(parts.Select(static part => part.Member).OfType<ISymbol>());
    }

    private static (string Text, Location Operand, ISymbol? Member) FormatArgument(IArgumentOperation argument, IParameterSymbol? target)
        => argument.Syntax is ArgumentSyntax { NameColon: { } name } syntax && target is not null && !IsSame(argument.Parameter, target)
            ? (Identifier(target) + Edit.Operand, Location.Create(syntax.SyntaxTree, TextSpan.FromBounds(name.Name.Span.End, syntax.Span.End)), target)
            : (Edit.Operand.ToString(), (argument.Syntax as ArgumentSyntax ?? argument.Value.Syntax).GetLocation(), null);

    private static string? Delimiter(string? separator)
        => separator is [.., var last] && last is not '.' && char.GetUnicodeCategory(last) is not UnicodeCategory.OpenPunctuation ? separator + " " : separator;
}

file readonly record struct SyntaxCost(int Lines, int Casts, int Parentheses, int TypeArguments, int Declarations, int Types, int Nesting) {
    internal static SyntaxCost Of(SyntaxNode node, SemanticModel model, ImmutableArray<ITypeSymbol> exempt, CancellationToken token) {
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
            node.DescendantTokens().Count(static syntaxToken => syntaxToken.IsKind(SyntaxKind.IdentifierToken) && syntaxToken.Parent is not SimpleNameSyntax),
            names[false].Count(),
            Nesting: 0);
    }

    public static SyntaxCost operator +(SyntaxCost left, SyntaxCost right)
        => new(
            left.Lines + right.Lines, left.Casts + right.Casts, left.Parentheses + right.Parentheses, left.TypeArguments + right.TypeArguments,
            left.Declarations + right.Declarations, left.Types + right.Types, Math.Max(left.Nesting, right.Nesting));

    internal bool IsWithin(SyntaxCost limit)
        => Lines <= limit.Lines && Casts <= limit.Casts && Parentheses <= limit.Parentheses && TypeArguments <= limit.TypeArguments
            && Declarations <= limit.Declarations && Types <= limit.Types && Nesting <= Math.Max(Depth.Limit, limit.Nesting);
}

file sealed class EditedTree(SyntaxTree source, ImmutableArray<Edit> edits, SemanticModel model, CancellationToken token) {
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

    internal bool HasNewError {
        get {
            ImmutableArray<Diagnostic> errors = [.. Edited.GetDiagnostics(Token).Where(static diagnostic => diagnostic.Severity is DiagnosticSeverity.Error)];
            if (errors.IsEmpty) return false;

            ImmutableArray<Diagnostic> existing = [.. Source.GetDiagnostics(Token).Where(static diagnostic => diagnostic.Severity is DiagnosticSeverity.Error)];
            return errors.Any(error => Origin(error.Location.SourceSpan.Start) is not { } origin || origin.SourceTree != Source
                || !existing.Any(previous => string.Equals(previous.Id, error.Id, StringComparison.Ordinal) && previous.Location.SourceSpan.Start == origin.SourceSpan.Start));
        }
    }

    internal int EditedPosition(int position) => position + Edits.TakeWhile(edit => edit.Target.SourceSpan.End <= position).Sum(Growth);

    internal TextSpan EditedSpan(Edit edit) => new(edit.Target.SourceSpan.Start + Edits.TakeWhile(other => !ReferenceEquals(other, edit)).Sum(Growth), edit.Target.SourceSpan.Length + Growth(edit));

    private ImmutableArray<(Edit Edit, Location Source, TextSpan Edited)> Copies => field.IsDefault ? field = [.. Edits.SelectMany(CopiesOf)] : field;

    private IEnumerable<(Edit Edit, Location Source, TextSpan Edited)> CopiesOf(Edit edit)
        => edit is Edit.Replacement { Operands.IsEmpty: false } replacement
            ? replacement.Text.Split(Edit.Operand).Zip(replacement.Operands, static (literal, operand) => (Literal: literal, Operand: operand))
                .Aggregate((End: EditedSpan(replacement).Start, Copies: ImmutableStack<(Edit Edit, Location Source, TextSpan Edited)>.Empty), (copied, row) => (
                    copied.End + row.Literal.Length + row.Operand.SourceSpan.Length,
                    copied.Copies.Push((replacement, row.Operand, new TextSpan(copied.End + row.Literal.Length, row.Operand.SourceSpan.Length)))))
                .Copies
            : [];

    internal bool HasWholeOperands(Edit edit)
        => Copies.Where(copy => ReferenceEquals(copy.Edit, edit)).All(copy =>
            EditSite.NodeAt(copy.Source.SourceTree!, copy.Source.SourceSpan, Token) is null || EditSite.NodeAt(Edited, copy.Edited, Token) is not null);

    internal Location? Origin(int position)
        => Edits.Any(edit => EditedSpan(edit).Contains(position))
            ? Copies.Where(copy => copy.Edited.Contains(position))
                .Select(copy => Location.Create(copy.Source.SourceTree!, new TextSpan(copy.Source.SourceSpan.Start + position - copy.Edited.Start, 0))).FirstOrDefault()
            : Location.Create(Source, new TextSpan(position - Edits.TakeWhile(edit => EditedSpan(edit).End <= position).Sum(Growth), 0));

    private static int Growth(Edit edit)
        => edit switch {
            Edit.Removal removal => -removal.Target.SourceSpan.Length,
            Edit.Replacement replacement => replacement.Text.Length + replacement.Operands.Sum(static operand => operand.SourceSpan.Length - 1) - replacement.Target.SourceSpan.Length,
        };
}

file sealed class EditSite(EditedTree tree, Edit edit, ImmutableArray<(SyntaxNode Before, SyntaxNode After)> path, SemanticModel? editedModel) {
    private SemanticModel Model => tree.Model;

    internal SyntaxCost CostBefore
        => edit is Edit.Removal
            ? path[0].Before.ChildNodes().Where(node => edit.Target.SourceSpan.Contains(node.Span))
                .Aggregate(default(SyntaxCost), (sum, node) => sum + SyntaxCost.Of(node, Model, [], tree.Token))
            : SyntaxCost.Of(path[0].Before, Model, [], tree.Token) with { Nesting = tree.DepthOf(path[0].Before) };

    internal SyntaxCost CostAfter
        => edit is Edit.Replacement replacement && editedModel is not null
            ? SyntaxCost.Of(path[0].After, editedModel, [.. replacement.Members.OfType<ITypeSymbol>().SelectMany(static type => Iterate(type, static nested => nested.ContainingType))], tree.Token)
                with { Nesting = tree.DepthOf(path[0].After) }
            : default;

    internal bool KeepsMeaning
        => editedModel is not { } edited
        || edit switch {
            Edit.Removal => path.All(pair => KeepsBinding(pair.Before, pair.After, edited)),
            Edit.Replacement replacement => KeepsConversion(edited) && KeepsNames(replacement, edited)
                && edited.GetOperation(path[0].After, tree.Token)?.DescendantsAndSelf()
                    .Any(static operation => operation is IInvalidOperation || operation.Type is IErrorTypeSymbol) is not true
                && path.Skip(1).All(pair => KeepsBinding(pair.Before, pair.After, edited)),
        };

    // --- [PLACEMENT]

    internal static EditSite? Of(EditedTree tree, Edit edit) {
        ImmutableArray<(SyntaxNode Before, SyntaxNode After)> path = edit switch {
            Edit.Removal removal => RemovalPath(tree, removal.Target.SourceSpan),
            Edit.Replacement replacement => ReplacementPath(tree, replacement),
        };
        int container = path.Select(static (pair, index) => CanSpeculate(pair.Before) && CanSpeculate(pair.After) ? index : -1).DefaultIfEmpty(-1).Max();
        return path.IsEmpty ? null : new(
            tree, edit, container < 0 ? path : [.. path.Take(container + 1)],
            container < 0
                ? edit is Edit.Removal ? null : tree.EditedModel
                : SpeculativeModel(tree.Model, path[container].Before.SpanStart, path[container].After) ?? tree.EditedModel);
    }

    private static ImmutableArray<(SyntaxNode Before, SyntaxNode After)> ReplacementPath(EditedTree tree, Edit.Replacement edit)
        => NodeAt(tree.Source, edit.Target.SourceSpan, tree.Token) is { } before && NodeAt(tree.Edited, tree.EditedSpan(edit), tree.Token) is { } after
            && tree.HasWholeOperands(edit)
            && before.Ancestors().Select(static node => node.RawKind).SequenceEqual(after.Ancestors().Select(static node => node.RawKind))
            ? [.. before.AncestorsAndSelf().Zip(after.AncestorsAndSelf(), static (left, right) => (left, right))]
            : [];

    private static ImmutableArray<(SyntaxNode Before, SyntaxNode After)> RemovalPath(EditedTree tree, TextSpan target) {
        SyntaxNode root = tree.Source.GetRoot(tree.Token);
        SyntaxNode parent = root.FindNode(target).AncestorsAndSelf().FirstOrDefault(node => !target.Contains(node.Span)) ?? root;
        SyntaxToken last = parent.GetLastToken(includeZeroWidth: true);
        SyntaxToken anchor = target.Contains(last.Span) ? root.FindToken(target.Start).GetPreviousToken() : last;
        return anchor.Parent is { } before && tree.Edited.GetRoot(tree.Token).FindToken(tree.EditedPosition(anchor.SpanStart)).Parent is { } after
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
        => FirstExpression(path[0].Before) is not { } before || FirstExpression(path[0].After) is not { } after
        || Model.GetOperation(before, tree.Token)?.Parent is IExpressionStatementOperation
        || Model.GetTypeInfo(before, tree.Token).ConvertedType is { SpecialType: SpecialType.System_Void }
        || (HasSameType(before, after, edited) && (edited.GetTypeInfo(after, tree.Token).ConvertedType is null || edited.GetConversion(after, tree.Token).IsImplicit));

    private bool KeepsBinding(SyntaxNode before, SyntaxNode after, SemanticModel edited)
        => before is not ExpressionSyntax
        || ((before is AnonymousFunctionExpressionSyntax || IsSameSymbol(Model.GetSymbolInfo(before, tree.Token).Symbol, edited.GetSymbolInfo(after, tree.Token).Symbol))
            && HasSameType(before, after, edited));

    private bool KeepsNames(Edit.Replacement replacement, SemanticModel edited) {
        ImmutableArray<(SimpleNameSyntax Name, ISymbol? Symbol, Location? Origin)> names = [
            .. path[0].After.DescendantNodesAndSelf().OfType<SimpleNameSyntax>()
                .Select(name => (name, edited.GetSymbolInfo(name, tree.Token).Symbol, tree.Origin(name.SpanStart))),
        ];
        return names.All(name => name.Symbol is not IErrorTypeSymbol && (name.Origin is { } origin
            ? IsSameSymbol(SymbolAt(origin), name.Symbol) || replacement.Rebound.Any(member => IsSame(member, name.Symbol))
            : name.Symbol is not null || edited.GetOperation(name.Name.Parent!, tree.Token) is INameOfOperation))
            && replacement.Members.All(member => names.Any(name => name.Origin is null && name.Symbol is { } symbol && (member switch {
                IParameterSymbol parameter when symbol is IParameterSymbol target
                    => IsSame(parameter, target) || (name.Name.Parent is not NameColonSyntax && parameter.Ordinal == target.Ordinal
                        && target.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.AnonymousFunction }),
                { IsDefinition: true } => IsSame(member, symbol) || IsSameSymbol(member, symbol),
                _ => IsSameSymbol(member, symbol),
            })));
    }

    private ISymbol? SymbolAt(Location origin)
        => tree.ModelOf(origin.SourceTree!) is var model
            && origin.SourceTree!.GetRoot(tree.Token).FindToken(origin.SourceSpan.Start).Parent is { } node
            ? node is SimpleNameSyntax ? model.GetSymbolInfo(node, tree.Token).Symbol : model.GetDeclaredSymbol(node, tree.Token)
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
                    .Select(location => location.SourceTree == tree.Edited ? tree.Origin(location.SourceSpan.Start) : location)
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
        => IsSameSymbol(Model.GetTypeInfo(before, tree.Token).ConvertedType, edited.GetTypeInfo(after, tree.Token).ConvertedType);

    private static ExpressionSyntax? FirstExpression(SyntaxNode node)
        => node.DescendantNodesAndSelf().TakeWhile(descendant => descendant.Span == node.Span).OfType<ExpressionSyntax>().FirstOrDefault();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Edits {
    private static readonly SymbolDisplayFormat s_escapedFormat
        = SymbolDisplayFormat.MinimallyQualifiedFormat.AddMiscellaneousOptions(SymbolDisplayMiscellaneousOptions.EscapeKeywordIdentifiers);

    // --- [EDITS]

    internal static Edit.Replacement Replace(SyntaxNode target, Rewrite rewrite) => rewrite.ToEdit(target.GetLocation());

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
        => new Edit.Removal(Location.Create(target.SyntaxTree, SpanWithSeparator(target is AttributeSyntax { Parent: AttributeListSyntax { Attributes.Count: 1 } list } ? list : target, token)));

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
        => rule.TryWith(site, model, edits, token, arguments) ?? Diagnostic.Create(rule, site, [.. arguments]);

    internal static Diagnostic? TryWith(
        this DiagnosticDescriptor rule, Location site, SemanticModel model, ImmutableArray<Edit> edits, CancellationToken token, params ImmutableArray<object?> arguments) {
        if (edits.IsEmpty) return null;

        ImmutableArray<Edit> typed = [.. edits.Select(edit => WriteTypes(edit, model))];
        ImmutableArray<Edit> flat = [.. typed.Where(edit => !IsInsideOperand(edit, typed)).Select(edit => Flatten(edit, typed))];
        return IsValid(flat, model, token)
            ? Diagnostic.Create(rule, site, TextChanges.ToLocations(flat), TextChanges.ToProperties(flat), [.. arguments])
            : null;
    }

    private static bool IsInsideOperand(Edit edit, ImmutableArray<Edit> edits)
        => edits.OfType<Edit.Replacement>().Any(outer => !ReferenceEquals(outer, edit) && outer.Operands.Any(operand => TextChanges.Contains(operand, edit.Target)));

    private static Edit Flatten(Edit edit, ImmutableArray<Edit> edits) {
        if (edit is not Edit.Replacement { Operands.IsEmpty: false } replacement
            || !edits.Any(other => !ReferenceEquals(other, replacement) && replacement.Operands.Any(operand => TextChanges.Contains(operand, other.Target))))
            return edit;

        ImmutableArray<Edit> others = [.. edits.Where(other => !ReferenceEquals(other, replacement))];
        ImmutableArray<(string Text, ImmutableArray<Location> Operands, ImmutableArray<ISymbol> Members, ImmutableArray<ISymbol> Rebound)> spliced = [
            .. replacement.Operands.Select(operand => Splice(operand, others)),
        ];
        string text = string.Concat(replacement.Text.Split(Edit.Operand).Zip(spliced.Select(static row => row.Text).Append(""), static (literal, piece) => literal + piece));
        return text.Length is 0
            ? new Edit.Removal(replacement.Target)
            : replacement with {
                Text = text,
                Operands = [.. spliced.SelectMany(static row => row.Operands)],
                Members = [.. replacement.Members, .. spliced.SelectMany(static row => row.Members)],
                Rebound = [.. replacement.Rebound, .. spliced.SelectMany(static row => row.Rebound)],
            };
    }

    private static (string Text, ImmutableArray<Location> Operands, ImmutableArray<ISymbol> Members, ImmutableArray<ISymbol> Rebound) Splice(
        Location operand, ImmutableArray<Edit> edits) {
        ImmutableArray<Edit> inside = [.. edits.Where(edit => TextChanges.Contains(operand, edit.Target))];
        if (inside.IsEmpty) return (Edit.Operand.ToString(), [operand], [], []);

        ImmutableArray<Edit> outermost = [
            .. inside.Where(edit => !IsInsideOperand(edit, inside) && !inside.Any(other => !ReferenceEquals(other, edit) && TextChanges.Contains(other.Target, edit.Target)))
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
            string.Concat(gaps.Zip(flat.Select(static edit => edit is Edit.Replacement replacement ? replacement.Text : "").Append(""),
                static (gap, text) => (gap.SourceSpan.IsEmpty ? "" : Edit.Operand.ToString()) + text)),
            [.. gaps.Zip(flat.Select(static edit => edit is Edit.Replacement replacement ? replacement.Operands : []).Append([]),
                static (gap, operands) => gap.SourceSpan.IsEmpty ? operands : operands.Insert(0, gap)).SelectMany(static operands => operands)],
            [.. flat.OfType<Edit.Replacement>().SelectMany(static edit => edit.Members)],
            [.. flat.OfType<Edit.Replacement>().SelectMany(static edit => edit.Rebound)]);
    }

    private static Edit WriteTypes(Edit edit, SemanticModel model)
        => edit is Edit.Replacement { Types.IsEmpty: false, Target.SourceTree: { } tree } replacement
            && (tree == model.SyntaxTree ? model : model.Compilation.GetSemanticModel(tree)) is var treeModel
                ? replacement with {
                    Text = string.Concat(replacement.Text.Split(Edit.Type).Zip(
                        replacement.Types.Select(type => type.ToMinimalDisplayString(treeModel, replacement.Target.SourceSpan.Start, s_escapedFormat)).Append(""),
                        static (text, type) => text + type)),
                    Members = [.. replacement.Members, .. replacement.Types.SelectMany(NamedTypes)],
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

    private static bool IsValid(ImmutableArray<Edit> edits, SemanticModel model, CancellationToken token) {
        if (edits.IsEmpty || edits.Select(static edit => edit.Target).ToImmutableHashSet().Count != edits.Length
            || edits.Any(edit => OverlapsAnother(edit, edits))
            || edits.Any(edit => RemovesTrivia(edit, edits, token)))
            return false;

        ImmutableArray<EditedTree> trees = [.. edits.GroupBy(static edit => edit.Target.SourceTree!, (tree, changes) => new EditedTree(tree, [.. changes], model, token))];
        if (trees.Any(static tree => tree.HasNewError)) return false;

        ImmutableArray<EditSite?> sites = [.. from tree in trees from edit in tree.Edits select EditSite.Of(tree, edit)];
        if (sites.Any(static site => site is null)) return false;

        ImmutableArray<EditSite> placed = [.. sites.OfType<EditSite>()];
        return placed.Aggregate(default(SyntaxCost), static (sum, site) => sum + site.CostAfter)
            .IsWithin(placed.Aggregate(default(SyntaxCost), static (sum, site) => sum + site.CostBefore))
            && placed.All(static site => site.KeepsMeaning);
    }

    private static bool OverlapsAnother(Edit edit, ImmutableArray<Edit> edits)
        => edits.Any(other => !ReferenceEquals(other, edit)
            && (TextChanges.Overlap(edit.Target, other.Target)
                || (other is Edit.Replacement replacement && replacement.Operands.Any(operand => TextChanges.Contains(operand, edit.Target)))));

    private static bool RemovesTrivia(Edit edit, ImmutableArray<Edit> edits, CancellationToken token)
        => edit.Target.SourceTree!.GetRoot(token).DescendantTrivia(edit.Target.SourceSpan).Any(trivia =>
            trivia.Kind() is not (SyntaxKind.WhitespaceTrivia or SyntaxKind.EndOfLineTrivia) && edit.Target.SourceSpan.OverlapsWith(trivia.Span)
            && !edits.OfType<Edit.Replacement>().Any(other => other.Operands.Any(operand => operand.SourceTree == edit.Target.SourceTree && operand.SourceSpan.Contains(trivia.Span))));
}
