using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class EditBinding(SemanticModel model, ImmutableArray<Edit> edits, CancellationToken token) {
    private sealed class EditedTree(SyntaxTree source, IEnumerable<Edit> edits, CancellationToken token) {
        private readonly ImmutableArray<(Edit Edit, TextChange Change)> _changes = [
            .. edits.OrderBy(static edit => edit.Target.SourceSpan).Select(edit => (edit, TextChanges.Render(edit, token))),
        ];

        internal SyntaxTree Source { get; } = source;
        internal CancellationToken Token { get; } = token;

        internal SyntaxTree Edited => field ??= Source.WithChangedText(Source.GetText(Token).WithChanges(_changes.Select(static item => item.Change)));

        internal ImmutableArray<(Edit Item, TextSpan Span)> Placements
            => field.IsDefault ? field = [.. TextChanges.Place(_changes.Select(static item => (item.Edit, item.Change.Span, item.Change.NewText!.Length)))] : field;

        private ImmutableArray<(Edit Edit, Location Source, TextSpan Span)> Copies
            => field.IsDefault ? field = [
                .. from placement in Placements
                   let replacement = placement.Item as Edit.Replacement
                   where replacement is { Operands.IsEmpty: false }
                   from copy in TextChanges.Copies(replacement, placement.Span.Start)
                   select (placement.Item, copy.Source, copy.Span),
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
    }

    private readonly record struct SyntaxCost(int Lines, int Casts, int Parentheses, int TypeArguments, int Declarations, int Types, int Nesting) {
        internal static SyntaxCost Of(SyntaxNode node, SemanticModel model, CancellationToken token, Func<ITypeSymbol, bool>? exempt = null) {
            FileLinePositionSpan lines = node.SyntaxTree.GetLineSpan(node.Span, token);
            SyntaxCost Name(SyntaxCost cost, SimpleNameSyntax name)
                => !name.IsVar && model.GetSymbolInfo(name, token).Symbol is ITypeSymbol type
                    ? exempt?.Invoke(type) is true ? cost : cost with { Types = cost.Types + 1, TypeArguments = cost.TypeArguments + name.Arity }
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

    private sealed class Site(EditBinding binding, EditedTree tree, Edit edit, ImmutableArray<(SyntaxNode Before, SyntaxNode After)> path) {
        internal SyntaxNode Scope => path[0].After.FirstAncestorOrSelf<MemberDeclarationSyntax>() ?? path[^1].After;

        internal bool LosesNullState
            => path.Any(pair => pair is (ExpressionSyntax before, ExpressionSyntax after)
                && Model.GetTypeInfo(before, tree.Token).ConvertedNullability.FlowState is NullableFlowState.NotNull
                && Edited.GetTypeInfo(after, tree.Token).ConvertedNullability.FlowState is NullableFlowState.MaybeNull);

        internal SyntaxCost CostBefore
            => edit is Edit.Removal
                ? path[0].Before.ChildNodes().Where(node => edit.Target.SourceSpan.Contains(node.Span))
                    .Aggregate(default(SyntaxCost), (sum, node) => sum + SyntaxCost.Of(node, Model, tree.Token))
                : SyntaxCost.Of(path[0].Before, Model, tree.Token) with { Nesting = binding.DepthOf(path[0].Before) };

        internal SyntaxCost CostAfter
            => edit is Edit.Replacement replacement
                ? SyntaxCost.Of(path[0].After, Edited, tree.Token, type => replacement.Members.OfType<ITypeSymbol>()
                    .SelectMany(static member => Iterate(member, static nested => nested.ContainingType))
                    .Any(member => IsSameSymbol(member.OriginalDefinition, type.OriginalDefinition)))
                    with { Nesting = binding.DepthOf(path[0].After) }
                : default;

        internal bool KeepsMeaning
            => edit switch {
                Edit.Removal => path.All(pair => KeepsBinding(pair.Before, pair.After)),
                Edit.Replacement replacement => KeepsConversion(replacement.Conversion) && KeepsNames(replacement)
                    && Edited.GetOperation(path[0].After, tree.Token)?.DescendantsAndSelf()
                        .Any(static operation => operation is IInvalidOperation || operation.Type is IErrorTypeSymbol) is not true
                    && path.Skip(1).All(pair => KeepsBinding(pair.Before, pair.After)),
            };

        private SemanticModel Model => binding.ModelOf(tree.Source);
        private SemanticModel Edited => binding.ModelOf(tree.Edited);

        // --- [PLACEMENT]

        internal static Site? Of(EditBinding binding, EditedTree tree, Edit edit, TextSpan span) {
            ImmutableArray<(SyntaxNode Before, SyntaxNode After)> path = edit switch {
                Edit.Removal => RemovalPath(tree, edit.Target.SourceSpan),
                Edit.Replacement when tree.HasWholeOperands(edit)
                    => Path(NodeAt(tree.Source, edit.Target.SourceSpan, tree.Token), NodeAt(tree.Edited, span, tree.Token)),
                _ => [],
            };
            return path.IsEmpty ? null : new(binding, tree, edit, path);
        }

        internal static SyntaxNode? NodeAt(SyntaxTree tree, TextSpan span, CancellationToken token)
            => tree.GetRoot(token).FindNode(span, getInnermostNodeForTie: true).AncestorsAndSelf().TakeWhile(node => node.Span == span).LastOrDefault();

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

        // --- [BINDING]

        private bool KeepsConversion(IMethodSymbol? expected)
            => FirstExpression(path[0].Before) is not { } before || FirstExpression(path[0].After) is not { } after
            || Model.GetOperation(before, tree.Token)?.Parent is IExpressionStatementOperation
            || Model.GetTypeInfo(before, tree.Token).ConvertedType is { SpecialType: SpecialType.System_Void }
            || (HasSameType(before, after, expected)
                && Edited.GetConversion(after, tree.Token) is var conversion
                && (Edited.GetTypeInfo(after, tree.Token).ConvertedType is null || conversion.IsImplicit)
                && IsSameSymbol(expected ?? UserConversion(Model.GetConversion(before, tree.Token)), UserConversion(conversion)));

        private static ExpressionSyntax? FirstExpression(SyntaxNode node)
            => node.DescendantNodesAndSelf().TakeWhile(descendant => descendant.Span == node.Span).OfType<ExpressionSyntax>().FirstOrDefault();

        private static IMethodSymbol? UserConversion(Conversion conversion) => conversion.IsUserDefined ? conversion.MethodSymbol : null;

        private bool KeepsBinding(SyntaxNode before, SyntaxNode after)
            => before is not ExpressionSyntax
            || ((before is AnonymousFunctionExpressionSyntax || KeepsTarget(Model.GetSymbolInfo(before, tree.Token), Edited.GetSymbolInfo(after, tree.Token)))
                && HasSameType(before, after));

        private bool KeepsTarget(SymbolInfo before, SymbolInfo after)
            => before.CandidateReason == after.CandidateReason && IsSameSymbol(before.Symbol, after.Symbol)
            && before.CandidateSymbols.Length == after.CandidateSymbols.Length
            && before.CandidateSymbols.All(symbol => after.CandidateSymbols.Any(candidate => IsSameSymbol(symbol, candidate)));

        private bool KeepsNames(Edit.Replacement replacement) {
            ImmutableArray<(SimpleNameSyntax Name, ISymbol? Symbol, Location? Origin)> names = [
                .. path[0].After.DescendantNodesAndSelf().OfType<SimpleNameSyntax>()
                    .Select(name => (name, Edited.GetSymbolInfo(name, tree.Token).Symbol, tree.Origin(name.SpanStart))),
            ];
            return names.All(name => name.Symbol is not IErrorTypeSymbol && (name.Origin is { } origin
                ? IsSameSymbol(SymbolAt(origin), name.Symbol)
                : name.Symbol is not null || Edited.GetOperation(name.Name.Parent!, tree.Token) is INameOfOperation))
                && replacement.Members.All(member => names.Any(name => name.Origin is null && name.Symbol is { } symbol && (member switch {
                    IParameterSymbol parameter when symbol is IParameterSymbol target
                        => IsSameSymbol(parameter, target) || (name.Name.Parent is not NameColonSyntax && parameter.Ordinal == target.Ordinal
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
                (IArrayTypeSymbol before, IArrayTypeSymbol after) => before.Rank == after.Rank && before.IsSZArray == after.IsSZArray && IsSameSymbol(before.ElementType, after.ElementType),
                (IPointerTypeSymbol before, IPointerTypeSymbol after) => IsSameSymbol(before.PointedAtType, after.PointedAtType),
                (IDiscardSymbol before, IDiscardSymbol after) => IsSameSymbol(before.Type, after.Type),
                (IFunctionPointerTypeSymbol { Signature: var before }, IFunctionPointerTypeSymbol { Signature: var after })
                    => before.CallingConvention == after.CallingConvention && before.RefKind == after.RefKind && IsSameSymbol(before.ReturnType, after.ReturnType)
                    && before.UnmanagedCallingConventionTypes.Length == after.UnmanagedCallingConventionTypes.Length
                    && before.UnmanagedCallingConventionTypes.Zip(after.UnmanagedCallingConventionTypes, IsSameSymbol).All(static same => same)
                    && before.Parameters.Length == after.Parameters.Length
                    && before.Parameters.Zip(after.Parameters, (left, right) => left.RefKind == right.RefKind && IsSameSymbol(left.Type, right.Type)).All(static same => same),
                ( { } before, { } after) when before.Kind == after.Kind || (before, after) is (IRangeVariableSymbol, IParameterSymbol)
                    => SameDeclaration(before, after) && (before, after) switch {
                        (IMethodSymbol left, IMethodSymbol right) => AreSameTypes(left.TypeArguments, right.TypeArguments) && IsSameSymbol(left.ContainingType, right.ContainingType),
                        (INamedTypeSymbol left, INamedTypeSymbol right) => AreSameTypes(left.TypeArguments, right.TypeArguments) && IsSameSymbol(left.ContainingType, right.ContainingType),
                        (IFieldSymbol or IPropertySymbol or IEventSymbol, _) => IsSameSymbol(before.ContainingType, after.ContainingType),
                        _ => true,
                    },
                _ => false,
            };

        private bool SameDeclaration(ISymbol before, ISymbol after)
            => SymbolEqualityComparer.Default.Equals(before.OriginalDefinition, after.OriginalDefinition)
            || after.Locations.Where(static location => location.IsInSource).Select(binding.Origin).Any(origin => origin is not null
                && before.Locations.Any(location => location.SourceTree == origin.SourceTree && location.SourceSpan.Start == origin.SourceSpan.Start));

        private bool AreSameTypes(ImmutableArray<ITypeSymbol> left, ImmutableArray<ITypeSymbol> right) => left.Length == right.Length && left.Zip(right, IsSameSymbol).All(static same => same);

        private bool HasSameType(SyntaxNode before, SyntaxNode after, IMethodSymbol? expected = null) {
            TypeInfo original = Model.GetTypeInfo(before, tree.Token);
            TypeInfo replacement = Edited.GetTypeInfo(after, tree.Token);
            return IsSameSymbol(original.ConvertedType, replacement.ConvertedType)
                && (expected is not null || original.Type is not { IsValueType: true } value
                    || SymbolEqualityComparer.Default.Equals(value, original.ConvertedType) || IsSameSymbol(value, replacement.Type));
        }
    }

    private readonly Dictionary<SyntaxTree, SemanticModel> _models = new() { [model.SyntaxTree] = model };
    private readonly Dictionary<SyntaxNode, int> _depths = [];

    internal bool PreservesMeaning {
        get {
            if (edits.IsEmpty || TextChanges.HasOverlap(edits) || edits.Any(RemovesTrivia)) return false;

            ImmutableArray<Site> sites = [
                .. Trees.SelectMany(tree => tree.Placements.Select(placement => Site.Of(this, tree, placement.Item, placement.Span))).OfType<Site>(),
            ];
            return sites.Length == edits.Length && sites.Aggregate(default(SyntaxCost), static (sum, site) => sum + site.CostAfter)
                .IsWithin(sites.Aggregate(default(SyntaxCost), static (sum, site) => sum + site.CostBefore))
                && sites.All(static site => site.KeepsMeaning)
                && sites.GroupBy(static site => site.Scope.SyntaxTree).All(group => KeepsDiagnostics(group.Key, group));
        }
    }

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

    private bool KeepsDiagnostics(SyntaxTree edited, IEnumerable<Site> sites) {
        SemanticModel after = ModelOf(edited);
        Dictionary<SyntaxTree, ILookup<(string Id, int Start, DiagnosticSeverity Severity), Diagnostic>> original = [];

        return (from scope in sites.GroupBy(static site => site.Scope.Span)
                let compareWarnings = scope.Any(static site => site.LosesNullState)
                from diagnostic in after.GetDiagnostics(scope.Key, token)
                where diagnostic.Severity is DiagnosticSeverity.Error || (compareWarnings && diagnostic.Severity is DiagnosticSeverity.Warning)
                select diagnostic).All(diagnostic => Origin(diagnostic.Location) is { SourceTree: { } tree } origin
                    && (original.TryGetValue(tree, out ILookup<(string Id, int Start, DiagnosticSeverity Severity), Diagnostic>? diagnostics) ? diagnostics
                        : original[tree] = ModelOf(tree).GetDiagnostics(cancellationToken: token)
                            .ToLookup(static entry => (entry.Id, entry.Location.SourceSpan.Start, entry.Severity)))
                        .Contains((diagnostic.Id, origin.SourceSpan.Start, diagnostic.Severity)));
    }

    private bool RemovesTrivia(Edit edit)
        => edit.Target.SourceTree!.GetRoot(token).DescendantTrivia(edit.Target.SourceSpan).Any(trivia =>
            trivia.Kind() is not (SyntaxKind.WhitespaceTrivia or SyntaxKind.EndOfLineTrivia) && edit.Target.SourceSpan.OverlapsWith(trivia.Span)
            && !edits.OfType<Edit.Replacement>().Any(other => other.Operands.Any(operand => operand.SourceTree == edit.Target.SourceTree && operand.SourceSpan.Contains(trivia.Span))));
}
