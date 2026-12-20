using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class EditBinding(SemanticModel model, ImmutableArray<Edit> edits, CancellationToken token) {
    private readonly Dictionary<SyntaxTree, SemanticModel> _models = new() { [model.SyntaxTree] = model };

    private readonly Dictionary<SyntaxNode, int> _depths = [];

    private ImmutableArray<EditedTree> Trees
        => field.IsDefault ? field = [.. edits.GroupBy(static edit => edit.Target.SourceTree!, (source, group) => new EditedTree(source, group, token))] : field;

    private Compilation Changed => field ??= Trees.Aggregate(model.Compilation, static (compilation, tree) => compilation.ReplaceSyntaxTree(tree.Source, tree.Edited));

    private SemanticModel ModelOf(SyntaxTree tree)
        => _models.TryGetValue(tree, out SemanticModel? existing) ? existing
            : _models[tree] = (model.Compilation.ContainsSyntaxTree(tree) ? model.Compilation : Changed).GetSemanticModel(tree);

    private int DepthOf(SyntaxNode node)
        => node.FirstAncestorOrSelf<MemberDeclarationSyntax>() is not { } member ? 0
            : _depths.TryGetValue(member, out int depth) ? depth : _depths[member] = Depth.Of(member);

    private Location? Origin(Location site)
        => Trees.FirstOrDefault(tree => tree.Edited == site.SourceTree) is { } tree ? tree.Origin(site.SourceSpan.Start) : site;

    internal bool PreservesMeaning {
        get {
            if (edits.IsEmpty || TextChanges.HasOverlap(edits) || edits.Any(RemovesTrivia) || Trees.Any(static tree => tree.HasNewError)) return false;

            ImmutableArray<Site> sites = [
                .. Trees.SelectMany(tree => tree.Placements.Select(placement => Site.Of(this, tree, placement.Item, placement.Span))).OfType<Site>(),
            ];
            return sites.Length == edits.Length && sites.Aggregate(default(SyntaxCost), static (sum, site) => sum + site.CostAfter)
                .IsWithin(sites.Aggregate(default(SyntaxCost), static (sum, site) => sum + site.CostBefore))
                && sites.All(static site => site.KeepsMeaning);
        }
    }

    private bool RemovesTrivia(Edit edit)
        => edit.Target.SourceTree!.GetRoot(token).DescendantTrivia(edit.Target.SourceSpan).Any(trivia =>
            trivia.Kind() is not (SyntaxKind.WhitespaceTrivia or SyntaxKind.EndOfLineTrivia) && edit.Target.SourceSpan.OverlapsWith(trivia.Span)
            && !edits.OfType<Edit.Replacement>().Any(other => other.Operands.Any(operand => operand.SourceTree == edit.Target.SourceTree && operand.SourceSpan.Contains(trivia.Span))));

    // --- [POSITIONS]

    private sealed class EditedTree(SyntaxTree source, IEnumerable<Edit> edits, CancellationToken token) {
        private readonly ImmutableArray<(Edit Edit, TextChange Change)> _changes = [
            .. edits.OrderBy(static edit => edit.Target.SourceSpan).Select(edit => (edit, TextChanges.Render(edit, token))),
        ];

        internal SyntaxTree Source { get; } = source;

        internal SyntaxTree Edited => field ??= Source.WithChangedText(Source.GetText(Token).WithChanges(_changes.Select(static item => item.Change)));

        internal CancellationToken Token { get; } = token;

        internal ImmutableArray<(Edit Item, TextSpan Span)> Placements
            => field.IsDefault ? field = [.. TextChanges.Place(_changes.Select(static item => (item.Edit, item.Change.Span, item.Change.NewText!.Length)))] : field;

        private ImmutableArray<(Edit Edit, Location Source, TextSpan Span)> Copies
            => field.IsDefault ? field = [
                .. from placement in Placements
                   where placement.Item is Edit.Replacement { Operands.IsEmpty: false }
                   let replacement = (Edit.Replacement)placement.Item
                   from copy in TextChanges.Place(Enumerable.Range(0, replacement.Text.Length).Where(index => replacement.Text[index] == Edit.Operand)
                       .Zip(replacement.Operands, (index, operand) => (operand, new TextSpan(placement.Span.Start + index, 1), operand.SourceSpan.Length)))
                   select (placement.Item, copy.Item, copy.Span),
            ] : field;

        internal int EditedPosition(int position)
            => position + Placements.TakeWhile(item => item.Item.Target.SourceSpan.End <= position).Select(static item => item.Span.End - item.Item.Target.SourceSpan.End).LastOrDefault();

        internal Location? Origin(int position)
            => Placements.Any(item => item.Span.Contains(position))
                ? Copies.Where(copy => copy.Span.Contains(position))
                    .Select(copy => Location.Create(copy.Source.SourceTree!, new TextSpan(copy.Source.SourceSpan.Start + position - copy.Span.Start, 0))).FirstOrDefault()
                : Location.Create(Source, new TextSpan(position - Placements.TakeWhile(item => item.Span.End <= position)
                    .Select(static item => item.Span.End - item.Item.Target.SourceSpan.End).LastOrDefault(), 0));

        internal bool HasWholeOperands(Edit edit)
            => Copies.Where(copy => ReferenceEquals(copy.Edit, edit)).All(copy => Site.NodeAt(copy.Source.SourceTree!, copy.Source.SourceSpan, Token) is null
                || Site.NodeAt(Edited, copy.Span, Token) is not null);

        internal bool HasNewError {
            get {
                ImmutableArray<Diagnostic> errors = [.. Edited.GetDiagnostics(Token).Where(static diagnostic => diagnostic.Severity is DiagnosticSeverity.Error)];
                if (errors.IsEmpty) return false;

                ImmutableArray<Diagnostic> existing = [.. Source.GetDiagnostics(Token).Where(static diagnostic => diagnostic.Severity is DiagnosticSeverity.Error)];
                return errors.Any(error => Origin(error.Location.SourceSpan.Start) is not { } origin || origin.SourceTree != Source
                    || !existing.Any(previous => string.Equals(previous.Id, error.Id, StringComparison.Ordinal) && previous.Location.SourceSpan.Start == origin.SourceSpan.Start));
            }
        }
    }

    // --- [COST]

    private readonly record struct SyntaxCost(int Lines, int Casts, int Parentheses, int TypeArguments, int Declarations, int Types, int Nesting) {
        internal static SyntaxCost Of(SyntaxNode node, SemanticModel model, ImmutableArray<ITypeSymbol> exempt, CancellationToken token) {
            FileLinePositionSpan lines = node.SyntaxTree.GetLineSpan(node.Span, token);
            SyntaxCost Name(SyntaxCost cost, SimpleNameSyntax name)
                => !name.IsVar && model.GetSymbolInfo(name, token).Symbol is ITypeSymbol type
                    ? exempt.Contains(type, DeclarationComparer.s_shared) ? cost : cost with { Types = cost.Types + 1, TypeArguments = cost.TypeArguments + name.Arity }
                    : cost with { TypeArguments = cost.TypeArguments + name.Arity };

            return node.DescendantNodesAndTokensAndSelf().Aggregate(new SyntaxCost { Lines = lines.EndLinePosition.Line - lines.StartLinePosition.Line + 1 }, (cost, part) => part.AsNode() switch {
                CastExpressionSyntax => cost with { Casts = cost.Casts + 1 },
                ParenthesizedExpressionSyntax or ParenthesizedPatternSyntax => cost with { Parentheses = cost.Parentheses + 1 },
                SimpleNameSyntax name => Name(cost, name),
                null when part.IsKind(SyntaxKind.IdentifierToken) && part.Parent is not SimpleNameSyntax => cost with { Declarations = cost.Declarations + 1 },
                _ => cost,
            });
        }

        public static SyntaxCost operator +(SyntaxCost left, SyntaxCost right)
            => new(
                left.Lines + right.Lines, left.Casts + right.Casts, left.Parentheses + right.Parentheses, left.TypeArguments + right.TypeArguments,
                left.Declarations + right.Declarations, left.Types + right.Types, Math.Max(left.Nesting, right.Nesting));

        internal bool IsWithin(SyntaxCost limit)
            => Lines <= limit.Lines && Casts <= limit.Casts && Parentheses <= limit.Parentheses && TypeArguments <= limit.TypeArguments
                && Declarations <= limit.Declarations && Types <= limit.Types && Nesting <= Math.Max(Depth.Limit, limit.Nesting);
    }

    // --- [BINDING]

    private sealed class Site(EditBinding binding, EditedTree tree, Edit edit, ImmutableArray<(SyntaxNode Before, SyntaxNode After)> path, SemanticModel? editedModel) {
        private SemanticModel Model => binding.ModelOf(tree.Source);

        internal SyntaxCost CostBefore
            => edit is Edit.Removal
                ? path[0].Before.ChildNodes().Where(node => edit.Target.SourceSpan.Contains(node.Span))
                    .Aggregate(default(SyntaxCost), (sum, node) => sum + SyntaxCost.Of(node, Model, [], tree.Token))
                : SyntaxCost.Of(path[0].Before, Model, [], tree.Token) with { Nesting = binding.DepthOf(path[0].Before) };

        internal SyntaxCost CostAfter
            => edit is Edit.Replacement replacement && editedModel is not null
                ? SyntaxCost.Of(path[0].After, editedModel, [.. replacement.Members.OfType<ITypeSymbol>().SelectMany(static type => Iterate(type, static nested => nested.ContainingType))], tree.Token)
                    with { Nesting = binding.DepthOf(path[0].After) }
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

        internal static Site? Of(EditBinding binding, EditedTree tree, Edit edit, TextSpan span) {
            ImmutableArray<(SyntaxNode Before, SyntaxNode After)> path = edit switch {
                Edit.Removal => RemovalPath(tree, edit.Target.SourceSpan),
                Edit.Replacement when tree.HasWholeOperands(edit)
                    => Path(NodeAt(tree.Source, edit.Target.SourceSpan, tree.Token), NodeAt(tree.Edited, span, tree.Token)),
                _ => [],
            };
            if (path.IsEmpty) return null;

            int container = path.Select(static (pair, index) => CanSpeculate(pair.Before) && CanSpeculate(pair.After) ? index : -1).Max();
            SemanticModel? speculative = container >= 0 && binding.Trees.Length is 1 && tree.Placements.Length is 1
                ? SpeculativeModel(binding.ModelOf(tree.Source), path[container].Before.SpanStart, path[container].After)
                : null;
            return new(binding, tree, edit, speculative is null ? path : [.. path.Take(container + 1)],
                speculative ?? (edit is Edit.Removal && container < 0 ? null : binding.ModelOf(tree.Edited)));
        }

        private static ImmutableArray<(SyntaxNode Before, SyntaxNode After)> RemovalPath(EditedTree tree, TextSpan target) {
            SyntaxNode root = tree.Source.GetRoot(tree.Token);
            SyntaxNode parent = root.FindNode(target).AncestorsAndSelf().FirstOrDefault(node => !target.Contains(node.Span)) ?? root;
            SyntaxToken last = parent.GetLastToken(includeZeroWidth: true);
            SyntaxToken anchor = target.Contains(last.Span) ? root.FindToken(target.Start).GetPreviousToken() : last;
            SyntaxToken edited = tree.Edited.GetRoot(tree.Token).FindToken(tree.EditedPosition(anchor.SpanStart));
            return anchor.Parent?.RawKind == edited.Parent?.RawKind ? [.. Path(anchor.Parent, edited.Parent).SkipWhile(pair => pair.Before != parent)] : [];
        }

        private static ImmutableArray<(SyntaxNode Before, SyntaxNode After)> Path(SyntaxNode? before, SyntaxNode? after)
            => before is not null && after is not null && before.Ancestors().Select(static node => node.RawKind).SequenceEqual(after.Ancestors().Select(static node => node.RawKind))
                ? [.. before.AncestorsAndSelf().Zip(after.AncestorsAndSelf(), static (left, right) => (left, right))]
                : [];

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
            => binding.ModelOf(origin.SourceTree!) is var model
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
                        .Select(binding.Origin)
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
}
