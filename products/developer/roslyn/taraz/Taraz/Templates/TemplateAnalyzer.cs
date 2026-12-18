using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct Operand(IOperation Value, ImmutableArray<ISymbol> Parameters) {
    internal bool IsImplicitThis => SkipConversions(Value) is IInstanceReferenceOperation { IsImplicit: true };

    internal bool Matches(IOperation value, ImmutableArray<ISymbol> parameters)
        => Parameters.SequenceEqual(parameters, SymbolEqualityComparer.Default) && OperationShape.Equivalent(SkipConversions(Value), SkipConversions(value));

    internal string LambdaHead
        => Parameters switch {
            [] => "",
            [var only] => $"{Modifier(only)}{Rewrite.Identifier(only)} => ",
            [var first, ..] => $"{Modifier(first)}({string.Join(", ", Parameters.Select(Rewrite.Identifier))}) => ",
        };

    private static string Modifier(ISymbol variable) => variable.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.AnonymousFunction, IsStatic: true } ? "static " : "";
}

internal sealed record Bindings(
    ImmutableDictionary<int, Operand> Operands,
    ImmutableDictionary<int, ITypeSymbol> Types,
    ImmutableDictionary<ISymbol, ISymbol> Locals) {
    internal static readonly Bindings s_empty = new([], [], ImmutableDictionary.Create<ISymbol, ISymbol>(SymbolEqualityComparer.Default));

    internal ISymbol SubjectLocal(ISymbol symbol) => Locals.TryGetValue(symbol, out ISymbol? local) ? local : symbol;

    internal ITypeSymbol Substitute(ITypeSymbol type, IMethodSymbol owner, Compilation? compilation)
        => type switch {
            ITypeParameterSymbol { Ordinal: var ordinal } when IsSame(type.ContainingSymbol, owner) && Types.TryGetValue(ordinal, out ITypeSymbol? argument) => argument,
            INamedTypeSymbol { IsGenericType: true, TypeArguments.Length: > 0 } named => Construct(named, owner, compilation),
            IArrayTypeSymbol array when compilation is not null && Substitute(array.ElementType, owner, compilation) is var element
                && !SymbolEqualityComparer.Default.Equals(element, array.ElementType)
                => compilation.CreateArrayTypeSymbol(element, array.Rank),
            _ => type,
        };

    private INamedTypeSymbol Construct(INamedTypeSymbol named, IMethodSymbol owner, Compilation? compilation) {
        ImmutableArray<ITypeSymbol> arguments = [.. named.TypeArguments.Select(argument => Substitute(argument, owner, compilation))];
        return arguments.SequenceEqual<ITypeSymbol>(named.TypeArguments, SymbolEqualityComparer.Default) ? named : named.ConstructedFrom.Construct([.. arguments]);
    }
}

internal sealed class BoundTemplate(
    DiagnosticDescriptor rule, IMethodSymbol owner, IAnonymousFunctionOperation patternLambda, IAnonymousFunctionOperation replacementLambda, CancellationToken token) {
    private readonly record struct Slot(int Parameter, int DotLength, ITypeSymbol? Type, string After);

    private readonly bool _isExpression = patternLambda.Syntax is LambdaExpressionSyntax { ExpressionBody: not null };

    private readonly (ImmutableArray<IOperation> Pattern, ILocalSymbol? Returned, int Anchor, bool Returns) _statement = ParseStatement(patternLambda.Body);

    private readonly (bool Complete, ImmutableArray<int> Parameters, ImmutableDictionary<int, int> EagerPositions) _evaluation = AnalyzeEvaluation(patternLambda, replacementLambda);

    private readonly (string Lead, ImmutableArray<Slot> Slots) _replacement = CompileReplacement(replacementLambda, token);

    private readonly bool _replacesExpression = replacementLambda.Syntax is LambdaExpressionSyntax { ExpressionBody: not null };

    private readonly ImmutableArray<ISymbol> _referencedMembers = [
        .. replacementLambda.Body.Descendants().Select(TargetSymbol).OfType<ISymbol>().Where(static member => member is not IMethodSymbol { MethodKind: MethodKind.DelegateInvoke })
            .Select(OriginalDeclaration).Distinct(SymbolEqualityComparer.Default),
    ];

    // --- [ROOTS]

    internal IOperation Root
        => field ??= _isExpression ? SingleOperation(patternLambda.Body)!
            : _statement.Pattern[_statement.Anchor] switch {
                IExpressionStatementOperation { Operation: var expression } => SkipConversions(expression),
                IVariableDeclarationGroupOperation { Declarations: [{ Declarators: [{ Initializer.Value: { } value }] }] } => SkipConversions(value),
                var statement => statement,
            };

    internal bool IsComplete => (_isExpression ? SingleOperation(patternLambda.Body) is not null : _statement.Anchor >= 0) && _evaluation.Complete;

    internal static bool IsResolved(IAnonymousFunctionOperation lambda)
        => lambda.Syntax is LambdaExpressionSyntax && lambda.Symbol.Parameters.All(static parameter => parameter.Type is not IErrorTypeSymbol)
            && !lambda.Descendants().Any(static operation => operation is IInvalidOperation || operation.Type is IErrorTypeSymbol);

    private static (ImmutableArray<IOperation> Pattern, ILocalSymbol? Returned, int Anchor, bool Returns) ParseStatement(IBlockOperation body) {
        ImmutableArray<IOperation> statements = BodyOf(body);
        ILocalSymbol? returned = statements is [.., IReturnOperation { ReturnedValue: { } value }] ? (SkipConversions(value) as ILocalReferenceOperation)?.Local : null;
        ImmutableArray<IOperation> pattern = returned is null ? statements : statements.RemoveAt(statements.Length - 1);
        int firstNonDeclaration = pattern.TakeWhile(static statement => statement is IVariableDeclarationGroupOperation).Count();
        return (pattern, returned, pattern.IsEmpty ? -1 : firstNonDeclaration < pattern.Length ? firstNonDeclaration : pattern.Length - 1, returned is null && statements is [.., IReturnOperation]);
    }

    private static (bool Complete, ImmutableArray<int> Parameters, ImmutableDictionary<int, int> EagerPositions) AnalyzeEvaluation(
        IAnonymousFunctionOperation pattern, IAnonymousFunctionOperation replacement) {
        ILookup<int, SyntaxNode> patternUses = Uses(pattern);
        ILookup<int, SyntaxNode> replacementUses = Uses(replacement);
        return (
            replacementUses.All(use => patternUses.Contains(use.Key)),
            [.. replacementUses.Select(static row => row.Key)],
            (from row in patternUses
             where row.Count() is 1 && replacementUses[row.Key].Count() is 1
                 && !IsDeferred(row.First(), pattern.Syntax) && !IsDeferred(replacementUses[row.Key].First(), replacement.Syntax)
             select new KeyValuePair<int, int>(row.Key, replacementUses[row.Key].First().SpanStart)).ToImmutableDictionary());
    }

    private static ILookup<int, SyntaxNode> Uses(IAnonymousFunctionOperation lambda)
        => lambda.Body.Descendants().OfType<IParameterReferenceOperation>().Where(reference => IsSame(reference.Parameter.ContainingSymbol, lambda.Symbol))
            .ToLookup(static reference => reference.Parameter.Ordinal, static reference => reference.Syntax);

    private static bool IsDeferred(SyntaxNode use, SyntaxNode root)
        => use.Ancestors().TakeWhile(node => node != root)
            .Any(node => node switch {
                AnonymousFunctionExpressionSyntax or LocalFunctionStatementSyntax or ForStatementSyntax or WhileStatementSyntax or DoStatementSyntax or SwitchExpressionArmSyntax => true,
                CommonForEachStatementSyntax loop => !loop.Expression.Span.Contains(use.Span),
                ConditionalExpressionSyntax conditional => !conditional.Condition.Span.Contains(use.Span),
                IfStatementSyntax branch => !branch.Condition.Span.Contains(use.Span),
                BinaryExpressionSyntax binary when binary.Kind() is SyntaxKind.LogicalAndExpression or SyntaxKind.LogicalOrExpression or SyntaxKind.CoalesceExpression
                    => binary.Right.Span.Contains(use.Span),
                _ => false,
            });

    private static (string Lead, ImmutableArray<Slot> Slots) CompileReplacement(IAnonymousFunctionOperation lambda, CancellationToken cancellation) {
        LambdaExpressionSyntax replacement = (LambdaExpressionSyntax)lambda.Syntax;
        SemanticModel? model = lambda.SemanticModel;
        SourceText text = replacement.SyntaxTree.GetText(cancellation);
        ImmutableArray<(int Start, int End, int Parameter, int DotLength, ITypeSymbol? Type)> slots = [
            .. (from row in Uses(lambda)
                from use in row
                let access = use.Parent is MemberAccessExpressionSyntax member && member.Expression == use ? member : null
                let dot = access is not null && model?.GetSymbolInfo(access, cancellation).Symbol
                    is not null and not (IMethodSymbol { IsExtensionMethod: true } or { ContainingType.IsExtension: true })
                    ? access.Name.SpanStart - use.Span.End
                    : 0
                select (Start: use.SpanStart, use.Span.End, Parameter: row.Key, DotLength: dot, Type: (ITypeSymbol?)null))
                .Concat(
                    from node in replacement.Body.DescendantNodesAndSelf().OfType<SimpleNameSyntax>()
                    where node is not IdentifierNameSyntax { IsVar: true }
                        && !(node.Parent is MemberAccessExpressionSyntax access && access.Name == node)
                        && !node.Ancestors().TakeWhile(ancestor => replacement.Body.Span.Contains(ancestor.Span))
                            .Any(ancestor => ancestor is SimpleNameSyntax && model?.GetSymbolInfo(ancestor, cancellation).Symbol is ITypeSymbol)
                    let type = model?.GetSymbolInfo(node, cancellation).Symbol as ITypeSymbol
                    where type is not null
                    select (Start: node.SpanStart, node.Span.End, Parameter: -1, DotLength: 0, Type: (ITypeSymbol?)type))
                .OrderBy(static slot => slot.Start),
        ];
        return (
            text.ToString(TextSpan.FromBounds(replacement.Body.SpanStart, slots.IsEmpty ? replacement.Body.Span.End : slots[0].Start)),
            [
                .. slots.Select((slot, index) => new Slot(
                    slot.Parameter, slot.DotLength, slot.Type,
                    text.ToString(TextSpan.FromBounds(slot.End, index + 1 < slots.Length ? slots[index + 1].Start : replacement.Body.Span.End)))),
            ]);
    }

    // --- [FINDINGS]

    internal bool Covers(IOperation subject, DiagnosticDescriptor descriptor) => rule.Equals(descriptor) && _isExpression && Matches(Root, subject, Bindings.s_empty).Any(KeepsEvaluation);

    internal Diagnostic? Find(IOperation subject, CompilationStart host, CancellationToken token)
        => subject.SemanticModel is { } model && (_isExpression ? FindExpression(subject, model) : FindStatements(subject, model, token)) is { } match
            && !IsCapturedAsSyntax(subject, host)
            ? rule.With(
                Location.Create(subject.Syntax.SyntaxTree, TextSpan.FromBounds(match.Sites[0].SpanStart, match.Sites[^1].Span.End)), model,
                [match.Rendered.Edit, .. match.Sites.Skip(1).Select(site => Edits.Remove(site, token))], token,
                SingleLine(string.Join(" ", match.Sites.Select(static site => site.ToString()))),
                SingleLine(match.Rendered.Display))
            : null;

    private (ImmutableArray<SyntaxNode> Sites, (Edit.Replacement Edit, string Display) Rendered)? FindExpression(IOperation subject, SemanticModel model)
        => Matches(Root, subject, Bindings.s_empty).FirstOrDefault(KeepsEvaluation) is { } match ? ([subject.Syntax], Render(subject.Syntax, model, match)) : null;

    private (ImmutableArray<SyntaxNode> Sites, (Edit.Replacement Edit, string Display) Rendered)? FindStatements(IOperation subject, SemanticModel model, CancellationToken token) {
        IOperation statement = ExplicitParent(subject) switch {
            IExpressionStatementOperation expression => expression,
            IVariableInitializerOperation {
                Parent: IVariableDeclaratorOperation { Parent: IVariableDeclarationOperation { Declarators.Length: 1, Parent: IVariableDeclarationGroupOperation { Declarations.Length: 1 } group } },
            } => group,
            _ => subject,
        };
        if (statement.Parent is not IBlockOperation { Operations: var siblings }) return null;

        int start = siblings.IndexOf(statement) - _statement.Anchor;
        int end = start + _statement.Pattern.Length;
        if (start < 0 || end > siblings.Length
            || (_statement.Pattern[0] is not IBlockOperation && siblings[start] is not IBlockOperation && siblings[start].Kind != _statement.Pattern[0].Kind))
            return null;

        ImmutableArray<IOperation> window = [.. siblings.Skip(start).Take(_statement.Pattern.Length)];
        if (MatchAll(_statement.Pattern, window, Bindings.s_empty).FirstOrDefault(KeepsEvaluation) is not { } match) return null;

        ISymbol? result = _statement.Returned is null ? null : match.SubjectLocal(_statement.Returned);
        if (_statement.Returned is not null && IsSame(result, _statement.Returned)) return null;

        bool ReferencesOutside(int stop, Func<ISymbol, bool> leaked)
            => siblings.Where((_, index) => index < start || index >= stop).SelectMany(static sibling => sibling.DescendantsAndSelf())
                .Any(operation => Variable(operation) is { } variable && leaked(variable));
        if (ReferencesOutside(end, variable => !IsSame(variable, result) && match.Locals.Values.Contains(variable, SymbolEqualityComparer.Default))) return null;

        ImmutableArray<SyntaxNode> sites = [.. window.Select(static matched => matched.Syntax)];
        return end < siblings.Length && siblings[end] is IReturnOperation { ReturnedValue: { } returnedValue } exit
            && SkipConversions(returnedValue) is ILocalReferenceOperation { Local: var local } && IsSame(local, result)
            && !ReferencesOutside(end + 1, variable => IsSame(variable, result))
                ? (sites.Add(exit.Syntax), Render(sites[0], model, match, prefix: "return ", suffix: ";"))
            : result is ILocalSymbol { DeclaringSyntaxReferences: [var reference, ..] }
                && reference.GetSyntax(token).Parent is VariableDeclarationSyntax { Type: var type }
                ? (sites, Render(sites[0], model, match, prefix: $" {Rewrite.Identifier(result)} = ", declaredType: type, suffix: ";"))
                : (sites, Render(sites[0], model, match, prefix: _statement.Returns ? "return " : "", suffix: ";"));
    }

    private bool KeepsEvaluation(Bindings match) {
        if (_evaluation.Parameters.Any(ordinal => !match.Operands.ContainsKey(ordinal))) return false;

        ImmutableArray<int> evaluated = [.. match.Operands.Where(static pair => pair.Value.Parameters.IsEmpty).Select(static pair => pair.Key)];
        return evaluated.All(ordinal => IsSideEffectFree(match.Operands[ordinal].Value))
            || (evaluated.All(_evaluation.EagerPositions.ContainsKey)
                && evaluated.OrderBy(ordinal => match.Operands[ordinal].Value.Syntax.SpanStart)
                    .SequenceEqual(evaluated.OrderBy(ordinal => _evaluation.EagerPositions[ordinal])));
    }

    // --- [MATCHING]

    private IEnumerable<Bindings> Matches(IOperation pattern, IOperation subject, Bindings bindings)
        => (SkipConversions(pattern), SkipConversions(subject)) switch {
            (IParameterReferenceOperation { Parameter: var parameter }, _) when IsSame(parameter.ContainingSymbol, patternLambda.Symbol)
                => BindParameter(parameter, parameter.Type, subject, [], bindings),
            (IInvocationOperation {
                TargetMethod: { MethodKind: MethodKind.DelegateInvoke, ReturnType: var type },
                Instance: IParameterReferenceOperation { Parameter: var function },
                Arguments: var arguments,
            }, _) when IsSame(function.ContainingSymbol, patternLambda.Symbol)
                => MatchInvocation(
                    function, type, subject, [.. arguments.Select(static argument => Variable(SkipConversions(argument.Value))).OfType<ISymbol>().Select(bindings.SubjectLocal)], bindings),
            _ when pattern.ConstantValue is { HasValue: true, Value: var expected }
                => subject.ConstantValue is { HasValue: true, Value: var actual } && Equals(OperationShape.Literal(expected), OperationShape.Literal(actual))
                    && Unify(pattern.Type, subject.Type, bindings) is { } typed ? [typed] : [],
            (var left, var right) when Combination.Of(left) is { } terms
                => Combination.Of(right) is { } combination && combination.HasShapeOf(terms) && Unify(left.Type, right.Type, bindings) is { } typed
                    ? MatchTerms(terms.Terms, combination, typed) : [],
            (IBinaryOperation left, IBinaryOperation right) when NormalizeComparison(left) is { } expected
                => NormalizeComparison(right) is { } actual && expected.Kind == actual.Kind
                    ? MatchAll([expected.Left, expected.Right], [actual.Left, actual.Right], bindings)
                        .Concat(expected.Kind is BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals
                            ? MatchAll([expected.Left, expected.Right], [actual.Right, actual.Left], bindings) : [])
                    : [],
            ((ILocalReferenceOperation or IParameterReferenceOperation) and var left, (ILocalReferenceOperation or IParameterReferenceOperation) and var right)
                => Variable(left) is { } expected && IsSame(bindings.SubjectLocal(expected), Variable(right)) ? [bindings] : [],
            (IInvocationOperation left, IInvocationOperation right)
                => (left.Instance is null) == (right.Instance is null) && Unify(left.TargetMethod, right.TargetMethod, bindings) is { } typed
                    ? MatchAll([.. Optional(left.Instance), .. Ordered(left.Arguments)], [.. Optional(right.Instance), .. Ordered(right.Arguments)], typed) : [],
            (IObjectCreationOperation left, IObjectCreationOperation right)
                => (left.Initializer is null) == (right.Initializer is null) && Unify(left.Constructor, right.Constructor, bindings) is { } typed
                    ? MatchAll([.. Ordered(left.Arguments), .. Optional(left.Initializer)], [.. Ordered(right.Arguments), .. Optional(right.Initializer)], typed) : [],
            (IMemberReferenceOperation left, IMemberReferenceOperation right)
                => left.Kind == right.Kind && (left.Instance is null) == (right.Instance is null) && Unify(left.Member, right.Member, bindings) is { } typed
                    ? MatchAll(
                        [.. Optional(left.Instance), .. Ordered((left as IPropertyReferenceOperation)?.Arguments ?? [])],
                        [.. Optional(right.Instance), .. Ordered((right as IPropertyReferenceOperation)?.Arguments ?? [])], typed)
                    : [],
            (IAnonymousFunctionOperation left, IAnonymousFunctionOperation right)
                => left.Symbol.IsAsync == right.Symbol.IsAsync && left.Symbol.RefKind == right.Symbol.RefKind
                    && left.Symbol.Parameters.Select(static parameter => parameter.RefKind).SequenceEqual(right.Symbol.Parameters.Select(static parameter => parameter.RefKind))
                    ? MatchLambdas(left, right, MapParameters(left.Symbol, right.Symbol, bindings)) : [],
            (IVariableDeclaratorOperation left, IVariableDeclaratorOperation right)
                => left.Symbol.RefKind == right.Symbol.RefKind && Unify(left.Symbol.Type, right.Symbol.Type, bindings) is { } typed
                    ? MatchAll([.. left.ChildOperations], [.. right.ChildOperations], typed with { Locals = typed.Locals.SetItem(left.Symbol, right.Symbol) }) : [],
            (IBlockOperation left, var right) => MatchAll(BodyOf(left), right is IBlockOperation block ? BodyOf(block) : [right], bindings),
            (var left, IBlockOperation { Operations: [var only] }) when left is not IBlockOperation => Matches(left, only, bindings),
            (IReturnOperation { ReturnedValue: { } left }, IReturnOperation { ReturnedValue: { } right }) => Matches(left, right, bindings),
            (var left, var right)
                => OperationShape.Of(left) is { Kind: not OperationKind.None } expected && OperationShape.Of(right) is var actual
                && expected.Kind == actual.Kind && Equals(expected.Detail, actual.Detail) && (expected.Member is null) == (actual.Member is null)
                && Unify(left.Type, right.Type, bindings) is { } typed && (expected.Member is null ? typed : Unify(expected.Member, actual.Member, typed)) is { } unified
                    ? MatchAll([.. left.ChildOperations], [.. right.ChildOperations], unified) : [],
        };

    private IEnumerable<Bindings> MatchLambdas(IAnonymousFunctionOperation pattern, IAnonymousFunctionOperation subject, Bindings bindings)
        => SingleOperation(pattern.Body) is IInvocationOperation { TargetMethod.MethodKind: MethodKind.DelegateInvoke } invocation && SingleOperation(subject.Body) is null
            ? Matches(invocation, subject.Body, bindings)
            : MatchAll(BodyOf(pattern.Body), BodyOf(subject.Body), bindings);

    private IEnumerable<Bindings> MatchInvocation(IParameterSymbol function, ITypeSymbol type, IOperation subject, ImmutableArray<ISymbol> parameters, Bindings bindings)
        => (SkipConversions(subject) is IInvocationOperation { TargetMethod.MethodKind: MethodKind.DelegateInvoke, Instance: { } target, Arguments: var arguments } && IsSideEffectFree(target)
            && Ordered(arguments).Select(static value => Variable(SkipConversions(value))).SequenceEqual(parameters, SymbolEqualityComparer.Default)
                ? BindParameter(function, function.Type, target, [], bindings)
                : [])
            .Concat(BindParameter(function, type, subject, parameters, bindings));

    private static Bindings MapParameters(IMethodSymbol pattern, IMethodSymbol subject, Bindings bindings)
        => bindings with { Locals = bindings.Locals.SetItems(pattern.Parameters.Zip(subject.Parameters, static (left, right) => new KeyValuePair<ISymbol, ISymbol>(left, right))) };

    private static ImmutableArray<IOperation> Optional(IOperation? operation) => operation is null ? [] : [operation];

    private static IEnumerable<IOperation> Ordered(ImmutableArray<IArgumentOperation> arguments)
        => arguments.OrderBy(static argument => argument.Parameter?.Ordinal).Select(static argument => argument.Value);

    private static ImmutableArray<IOperation> BodyOf(IBlockOperation block) => [.. block.Operations.Where(static step => step is not IReturnOperation { ReturnedValue: null, IsImplicit: true })];

    private IEnumerable<Bindings> MatchAll(ImmutableArray<IOperation> pattern, ImmutableArray<IOperation> subject, Bindings bindings)
        => pattern.Length == subject.Length
            ? pattern.Zip(subject, static (left, right) => (left, right)).Aggregate(Enumerable.Repeat(bindings, 1),
                (matches, pair) => matches.SelectMany(match => Matches(pair.left, pair.right, match)))
            : [];

    private IEnumerable<Bindings> MatchTerms(ImmutableArray<(IOperation Operand, bool Inverse)> pattern, Combination subject, Bindings bindings) {
        bool canReorder = subject.CanReorder;
        IEnumerable<Bindings> Pair(int index, ImmutableArray<(IOperation Operand, bool Inverse)> remaining, Bindings match)
            => remaining.IsEmpty ? [match]
                : from position in Enumerable.Range(0, canReorder ? remaining.Length : 1)
                  where remaining[position].Inverse == pattern[index].Inverse
                  from next in Matches(pattern[index].Operand, remaining[position].Operand, match)
                  from result in Pair(index + 1, remaining.RemoveAt(position), next)
                  select result;
        return Pair(0, subject.Terms, bindings);
    }

    private IEnumerable<Bindings> BindParameter(IParameterSymbol parameter, ITypeSymbol type, IOperation subject, ImmutableArray<ISymbol> parameters, Bindings bindings)
        => (from step in Iterate(subject, static operand => operand is IConversionOperation { IsImplicit: true, OperatorMethod: null } conversion ? conversion.Operand : null)
            from candidate in CandidateTypes(step)
            let unified = type.SpecialType is SpecialType.System_Void ? bindings
                : Unify(type, candidate, bindings)
                    ?? (IsImplicitlyConvertible(subject.SemanticModel, candidate, bindings.Substitute(type, owner, subject.SemanticModel?.Compilation)) ? bindings : null)
            where unified is not null
            select (Value: step, Bindings: unified)).FirstOrDefault() is { Bindings: { } typed, Value: var value }
            && CanBind(value, bindings, parameters)
            ? bindings.Operands.TryGetValue(parameter.Ordinal, out Operand earlier)
                ? earlier.Matches(value, parameters) ? [typed] : []
                : [typed with { Operands = typed.Operands.Add(parameter.Ordinal, new(value, parameters)) }]
            : [];

    private static IEnumerable<ITypeSymbol?> CandidateTypes(IOperation step)
        => step is IInstanceReferenceOperation && step.Type is { } instance
            ? BaseTypesAndSelf(instance).Concat(instance.AllInterfaces)
            : Enumerable.Repeat(step.Type, 1);

    private static bool IsImplicitlyConvertible(SemanticModel? model, ITypeSymbol? from, ITypeSymbol to)
        => from is not null && model?.Compilation.ClassifyConversion(from, to) is { IsImplicit: true, IsReference: true } or { IsImplicit: true, IsBoxing: true };

    private static bool CanBind(IOperation value, Bindings bindings, ImmutableArray<ISymbol> parameters)
        => value.DescendantsAndSelf().All(operation => operation is not IInvalidOperation && operation.Type is not IErrorTypeSymbol
            && operation.Syntax is not BaseExpressionSyntax
            && (operation is not IConditionalAccessInstanceOperation
                || Iterate(operation.Parent, static outer => outer.Parent).TakeWhile(outer => outer != value.Parent).Any(static outer => outer is IConditionalAccessOperation))
            && (Variable(operation) is not { } variable
                || !bindings.Locals.Values.Contains(variable, SymbolEqualityComparer.Default)
                || parameters.Contains(variable, SymbolEqualityComparer.Default)));

    internal static (BinaryOperatorKind Kind, IOperation Left, IOperation Right)? NormalizeComparison(IBinaryOperation binary)
        => binary.OperatorMethod is not null || binary.IsLifted ? null : binary.OperatorKind switch {
            var kind and (BinaryOperatorKind.GreaterThan or BinaryOperatorKind.GreaterThanOrEqual) => (ReversedComparison(kind), binary.RightOperand, binary.LeftOperand),
            var kind and (BinaryOperatorKind.LessThan or BinaryOperatorKind.LessThanOrEqual or BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals)
                => (kind, binary.LeftOperand, binary.RightOperand),
            _ => null,
        };

    // --- [TYPES]

    private Bindings? Unify(ISymbol? pattern, ISymbol? subject, Bindings bindings)
        => pattern is ITypeSymbol type ? Unify(type, subject as ITypeSymbol, bindings)
            : pattern is null || subject is null || !OverriddenMembersAndSelf(subject).Any(member => IsSame(pattern, member))
                || Unify(pattern.ContainingType?.TypeArguments ?? [], subject.ContainingType?.TypeArguments ?? [], bindings) is not { } outer ? null
            : (pattern, subject) is (IMethodSymbol left, IMethodSymbol right) ? Unify(left.TypeArguments, right.TypeArguments, outer)
            : outer;

    private Bindings? Unify(ImmutableArray<ITypeSymbol> pattern, ImmutableArray<ITypeSymbol> subject, Bindings bindings)
        => pattern.Length == subject.Length
            ? pattern.Zip(subject, static (left, right) => (left, right))
                .Aggregate((Bindings?)bindings, (unified, row) => unified is null ? null : Unify(row.left, row.right, unified))
            : null;

    private Bindings? Unify(ITypeSymbol? pattern, ITypeSymbol? subject, Bindings bindings)
        => (pattern, subject) switch {
            (IErrorTypeSymbol, _) or (_, IErrorTypeSymbol) => null,
            (null, null) => bindings,
            (ITypeParameterSymbol { Ordinal: var ordinal } type, { } actual) when IsSame(type.ContainingSymbol, owner)
                => !bindings.Types.TryGetValue(ordinal, out ITypeSymbol? earlier) ? bindings with { Types = bindings.Types.Add(ordinal, actual) }
                    : SymbolEqualityComparer.Default.Equals(earlier, actual) ? bindings
                    : null,
            (INamedTypeSymbol { IsGenericType: true } left, INamedTypeSymbol right)
                => IsSame(left, right) && Unify(left.ContainingType, right.ContainingType, bindings) is { } outer ? Unify(left.TypeArguments, right.TypeArguments, outer) : null,
            (IArrayTypeSymbol left, IArrayTypeSymbol right) => left.Rank == right.Rank ? Unify(left.ElementType, right.ElementType, bindings) : null,
            _ => SymbolEqualityComparer.Default.Equals(pattern, subject) ? bindings : null,
        };

    // --- [RENDERING]

    private (Edit.Replacement Edit, string Display) Render(
        SyntaxNode site, SemanticModel model, Bindings match, string prefix = "", SyntaxNode? declaredType = null, string suffix = "") {
        (string EditText, string DisplayText, string After, Location? Operand, ITypeSymbol? Type) RenderSlot(Slot slot) {
            if (slot.Type is { } type) {
                ITypeSymbol resolved = match.Substitute(type, owner, model.Compilation);
                return ($"{Edit.Type}", resolved.ToMinimalDisplayString(model, site.SpanStart), slot.After, null, resolved);
            }

            Operand operand = match.Operands[slot.Parameter];
            return operand.IsImplicitThis
                ? slot.DotLength > 0 ? ("", "", slot.After[slot.DotLength..], null, null) : ("this", "this", slot.After, null, null)
                : ($"{operand.LambdaHead}{Edit.Operand}", $"{operand.LambdaHead}{operand.Value.Syntax}", slot.After, operand.Value.Syntax.GetLocation(), null);
        }

        ImmutableArray<(string EditText, string DisplayText, string After, Location? Operand, ITypeSymbol? Type)> slots = [.. _replacement.Slots.Select(RenderSlot)];
        ImmutableArray<TextSpan> copies = [
            .. slots.Aggregate((End: _replacement.Lead.Length, Spans: ImmutableList<TextSpan>.Empty), static (state, slot)
                => (state.End + slot.DisplayText.Length + slot.After.Length, state.Spans.Add(new TextSpan(state.End, slot.DisplayText.Length)))).Spans,
        ];
        string body = _replacement.Lead + string.Concat(slots.Select(static slot => slot.DisplayText + slot.After));
        SyntaxNode parsed = _replacesExpression ? SyntaxFactory.ParseExpression(body) : SyntaxFactory.ParseStatement(body);
        ImmutableArray<(string EditText, string DisplayText, string After, Location? Operand, ITypeSymbol? Type)> parts = [
            .. slots.Zip(copies, (slot, copy) => slot.Operand is null || parsed.DescendantNodesAndSelf(copy).Any(node => node.Span == copy)
                ? slot
                : slot with { EditText = $"({slot.EditText})", DisplayText = $"({slot.DisplayText})" }),
        ];
        string head = prefix + _replacement.Lead;
        return (
            new(
                site.GetLocation(),
                (declaredType is null ? head : $"{Edit.Operand}{head}") + string.Concat(parts.Select(static part => part.EditText + part.After)) + suffix,
                [.. declaredType is null ? [] : new[] { declaredType.GetLocation() }, .. parts.Select(static part => part.Operand).OfType<Location>()]) {
                Members = _referencedMembers,
                Types = [.. parts.Select(static part => part.Type).OfType<ITypeSymbol>()],
            },
            (declaredType is null ? head : $"{declaredType}{head}") + string.Concat(parts.Select(static part => part.DisplayText + part.After)) + suffix);
    }

    private static string SingleLine(string code) => string.Join(" ", code.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public abstract class TemplateAnalyzer(params DiagnosticDescriptor[] rules) : CompilationStartAnalyzer(rules) {
    internal sealed override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ILookup<bool, BoundTemplate> templates = TemplateRows.Bind(host, token).ToLookup(static template => TargetSymbol(template.Root) is not null);
        ILookup<ISymbol, BoundTemplate> members = templates[true].ToLookup(static template => OriginalDeclaration(TargetSymbol(template.Root)!), SymbolEqualityComparer.Default);
        bool typeConversions = !templates[false].Any(static template => template.Root is IConversionOperation { Type: ITypeParameterSymbol });
        ILookup<(OperationKind, BinaryOperatorKind, SpecialType, int), BoundTemplate> shapes = templates[false].ToLookup(template => KeyOf(template.Root, typeConversions));
        bool needsConstant = templates[false].All(static template => HasConstantOperand(template.Root) && Combination.Of(template.Root) is null or { Terms.Length: 1 });
        IEnumerable<BoundTemplate> TemplatesFor(IOperation operation)
            => TargetSymbol(operation) is { } target ? members[OriginalDeclaration(target)] : shapes[KeyOf(operation, typeConversions)];
        IEnumerable<Diagnostic> Find(IEnumerable<BoundTemplate> candidates, IOperation operation, CancellationToken cancellation)
            => operation is { ConstantValue.HasValue: false, IsImplicit: false } && operation.Type is not IErrorTypeSymbol
                && candidates.Select(template => template.Find(operation, host, cancellation)).FirstOrDefault(static finding => finding is not null) is { } finding
                && !(ExplicitParent(operation) is IUnaryOperation { IsImplicit: false, ConstantValue.HasValue: false } parent
                    && TemplatesFor(parent).Any(template => template.Covers(parent, finding.Descriptor)))
                    ? [finding]
                    : [];

        return [
            .. members.Select(rows => new AnalyzerAction.MemberReference([rows.Key], (operation, analysis) => Find(rows, operation, analysis.CancellationToken))),
            new AnalyzerAction.Operation([.. templates[false].SelectMany(static template => KindsOf(template.Root)).Distinct()], (operation, analysis)
                => TargetSymbol(operation) is null && (!needsConstant || HasConstantOperand(operation)) && !IsCombinationOperand(operation)
                    ? Find(shapes[KeyOf(operation, typeConversions)], operation, analysis.CancellationToken)
                    : []),
        ];
    }

    private static IEnumerable<OperationKind> KindsOf(IOperation root) => Combination.OperatorOf(root) is BinaryOperatorKind.Add ? [OperationKind.Binary, OperationKind.Unary] : [root.Kind];

    private static bool HasConstantOperand(IOperation operation)
        => operation switch {
            IBinaryOperation { LeftOperand.ConstantValue.HasValue: true } or IBinaryOperation { RightOperand.ConstantValue.HasValue: true } => true,
            IBinaryOperation => false,
            IUnaryOperation { Operand: var operand } => HasConstantOperand(SkipConversions(operand)),
            _ => true,
        };

    private static bool IsCombinationOperand(IOperation operation)
        => Combination.OperatorOf(operation) is { } combining && operation.Parent is { ConstantValue.HasValue: false } parent
            && Combination.OperatorOf(parent) == combining && SymbolEqualityComparer.Default.Equals(parent.Type, operation.Type);

    private static (OperationKind Kind, BinaryOperatorKind Operator, SpecialType Type, int Width) KeyOf(IOperation operation, bool typeConversions)
        => Combination.OperatorOf(operation) is { } combining
            ? (OperationKind.Binary, combining, operation.Type?.SpecialType ?? SpecialType.None, 0)
            : operation is IBinaryOperation binary && BoundTemplate.NormalizeComparison(binary) is { Kind: var comparison }
                ? (OperationKind.Binary, comparison, SpecialType.None, 2)
            : typeConversions && operation is IConversionOperation
                ? (OperationKind.Conversion, BinaryOperatorKind.None, operation.Type?.SpecialType ?? SpecialType.None, 1)
            : (operation.Kind, BinaryOperatorKind.None, SpecialType.None, operation.ChildOperations.Count);
}
