using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct Operand(IOperation Value, ImmutableArray<ISymbol> Parameters) {
    internal bool IsImplicitThis => Value is IInstanceReferenceOperation { IsImplicit: true };

    internal bool Matches(IOperation value, ImmutableArray<ISymbol> parameters) => Parameters.SequenceEqual(parameters, SymbolEqualityComparer.Default) && OperationShape.Equivalent(Value, value);

    internal string LambdaHead
        => Parameters switch {
            [] => "",
            [var only] => $"{Modifier(only)}{Rewrite.Identifier(only)} => ",
            [var first, ..] => $"{Modifier(first)}({string.Join(", ", Parameters.Select(Rewrite.Identifier))}) => ",
        };

    private static string Modifier(ISymbol variable) => variable.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.AnonymousFunction, IsStatic: true } ? "static " : "";
}

internal readonly record struct Fragment(string Literal, SyntaxNode? Operand = null, ITypeSymbol? Type = null) {
    public override string ToString() => Literal + Operand + Type?.ToDisplayString(SymbolDisplayFormat.MinimallyQualifiedFormat);
}

internal sealed record Bindings(
    ImmutableDictionary<int, Operand> Operands,
    ImmutableDictionary<int, ITypeSymbol> Types,
    ImmutableDictionary<ISymbol, ISymbol> Locals) {
    internal static readonly Bindings s_empty = new([], [], ImmutableDictionary.Create<ISymbol, ISymbol>(SymbolEqualityComparer.Default));

    internal ISymbol SubjectLocal(ISymbol symbol) => Locals.TryGetValue(symbol, out ISymbol? local) ? local : symbol;

    internal ITypeSymbol Substitute(ITypeSymbol type, IMethodSymbol owner)
        => type is ITypeParameterSymbol { Ordinal: var ordinal } && IsSame(type.ContainingSymbol, owner) && Types.TryGetValue(ordinal, out ITypeSymbol? argument) ? argument : type;
}

internal sealed class BoundTemplate(DiagnosticDescriptor rule, IMethodSymbol owner, IAnonymousFunctionOperation patternLambda, IAnonymousFunctionOperation replacementLambda) {

    // --- [ROOTS]

    private ILookup<int, SyntaxNode> PatternUses { get; } = Uses(patternLambda);

    private ILookup<int, SyntaxNode> ReplacementUses { get; } = Uses(replacementLambda);

    private ImmutableArray<IOperation> Statements { get; } = BodyOf(patternLambda.Body);

    private bool IsExpression { get; } = patternLambda.Syntax is LambdaExpressionSyntax { ExpressionBody: not null };

    private int Anchor { get; } = BodyOf(patternLambda.Body).TakeWhile(static statement => statement is IVariableDeclarationGroupOperation).Count();

    private LambdaExpressionSyntax Replacement { get; } = (LambdaExpressionSyntax)replacementLambda.Syntax;

    private ImmutableArray<ISymbol> ReferencedMembers { get; } = [
        .. replacementLambda.Body.Descendants().Select(TargetSymbol).OfType<ISymbol>().Where(static member => member is not IMethodSymbol { MethodKind: MethodKind.DelegateInvoke })
            .Select(OriginalDeclaration).Distinct(SymbolEqualityComparer.Default),
    ];

    internal IOperation Root
        => field ??= IsExpression ? SingleOperation(patternLambda.Body)!
            : Statements[Anchor] is IExpressionStatementOperation { Operation: var expression } ? SkipConversions(expression)
            : Statements[Anchor];

    internal bool IsComplete => (IsExpression ? SingleOperation(patternLambda.Body) is not null : Anchor < Statements.Length) && ReplacementUses.All(use => PatternUses.Contains(use.Key));

    internal static bool IsResolved(IAnonymousFunctionOperation lambda)
        => lambda.Syntax is LambdaExpressionSyntax && lambda.Symbol.Parameters.All(static parameter => parameter.Type is not IErrorTypeSymbol)
            && !lambda.Descendants().Any(static operation => operation is IInvalidOperation || operation.Type is IErrorTypeSymbol);

    private static ILookup<int, SyntaxNode> Uses(IAnonymousFunctionOperation lambda)
        => lambda.Body.Descendants().OfType<IParameterReferenceOperation>().Where(reference => IsSame(reference.Parameter.ContainingSymbol, lambda.Symbol))
            .ToLookup(static reference => reference.Parameter.Ordinal, static reference => reference.Syntax);

    // --- [FINDINGS]

    internal bool Covers(IOperation subject, DiagnosticDescriptor descriptor) => rule.Equals(descriptor) && IsExpression && Matches(Root, subject, Bindings.s_empty).Any(KeepsEvaluation);

    internal Diagnostic? Find(IOperation subject, CompilationStart host, CancellationToken token)
        => subject.SemanticModel is { } model && (IsExpression ? FindExpression(subject, token) : FindStatements(subject, token)) is { } match
            && !IsCapturedAsSyntax(subject, host) && !subject.Descendants().Any(static operation => operation is IInvalidOperation || operation.Type is IErrorTypeSymbol)
            ? rule.With(
                Location.Create(subject.Syntax.SyntaxTree, TextSpan.FromBounds(match.Sites[0].SpanStart, match.Sites[^1].Span.End)), model,
                [Render(match.Sites[0], match.Text) with { Members = ReferencedMembers }, .. match.Sites.Skip(1).Select(site => Edits.Remove(site, token))], token,
                OnOneLine(string.Join(" ", match.Sites.Select(static site => site.ToString()))),
                OnOneLine(string.Concat(match.Text)))
            : null;

    private (ImmutableArray<SyntaxNode> Sites, ImmutableArray<Fragment> Text)? FindExpression(IOperation subject, CancellationToken token)
        => Matches(Root, subject, Bindings.s_empty).FirstOrDefault(KeepsEvaluation) is { } match ? ([subject.Syntax], FragmentsOf(match, token)) : null;

    private (ImmutableArray<SyntaxNode> Sites, ImmutableArray<Fragment> Text)? FindStatements(IOperation subject, CancellationToken token) {
        ILocalSymbol? returned = Statements is [.., IReturnOperation { ReturnedValue: { } value }] ? (SkipConversions(value) as ILocalReferenceOperation)?.Local : null;
        ImmutableArray<IOperation> pattern = returned is null ? Statements : Statements.RemoveAt(Statements.Length - 1);
        IOperation statement = subject.Parent is IExpressionStatementOperation expression ? expression : subject;
        ImmutableArray<IOperation> siblings = statement.Parent is IBlockOperation block ? block.Operations : [];
        int start = siblings.IndexOf(statement) - Anchor;
        ImmutableArray<IOperation> window = start < 0 ? [] : [.. siblings.Skip(start).Take(pattern.Length)];
        if (window.IsEmpty || MatchAll(pattern, window, Bindings.s_empty).FirstOrDefault(KeepsEvaluation) is not { } match) return null;

        ISymbol? result = returned is null ? null : match.SubjectLocal(returned);
        if (returned is not null && IsSame(result, returned)) return null;
        ImmutableArray<SyntaxNode> sites = [.. window.Select(static matched => matched.Syntax)];
        return siblings.Except(window).SelectMany(static sibling => sibling.DescendantsAndSelf())
                .Any(operation => Variable(operation) is { } variable && !IsSame(variable, result) && match.Locals.Values.Contains(variable, SymbolEqualityComparer.Default)) ? null
            : siblings.Skip(start + pattern.Length).FirstOrDefault() is IReturnOperation { ReturnedValue: ILocalReferenceOperation { Local: var local } } exit && IsSame(local, result)
                ? (sites.Add(exit.Syntax), [new("return "), .. FragmentsOf(match, token), new(";")])
            : result is ILocalSymbol { DeclaringSyntaxReferences: [var reference, ..] }
                && reference.GetSyntax(token).Parent is VariableDeclarationSyntax { Type: var type }
                ? (sites, [new("", type), new($" {Rewrite.Identifier(result)} = "), .. FragmentsOf(match, token), new(";")])
            : (sites, [new(returned is null && Statements is [.., IReturnOperation] ? "return " : ""), .. FragmentsOf(match, token), new(";")]);
    }

    private bool KeepsEvaluation(Bindings match) {
        if (ReplacementUses.Any(row => !match.Operands.ContainsKey(row.Key))) return false;

        ImmutableArray<int> evaluated = [.. match.Operands.Where(static pair => pair.Value.Parameters.IsEmpty).Select(static pair => pair.Key)];
        bool IsDeferred(SyntaxNode use)
            => use.Ancestors().TakeWhile(node => node != patternLambda.Syntax && node != Replacement)
                .Any(node => node is AnonymousFunctionExpressionSyntax or LocalFunctionStatementSyntax or ForStatementSyntax or WhileStatementSyntax
                    or DoStatementSyntax or ConditionalExpressionSyntax or SwitchExpressionArmSyntax
                    || (node is CommonForEachStatementSyntax loop && !loop.Expression.Span.Contains(use.Span)));
        return evaluated.All(ordinal => IsSideEffectFree(match.Operands[ordinal].Value))
            || (evaluated.All(ordinal => PatternUses[ordinal].Count() is 1 && ReplacementUses[ordinal].Count() is 1 && !PatternUses[ordinal].Concat(ReplacementUses[ordinal]).Any(IsDeferred))
                && evaluated.OrderBy(ordinal => match.Operands[ordinal].Value.Syntax.SpanStart)
                    .SequenceEqual(evaluated.OrderBy(ordinal => ReplacementUses[ordinal].First().SpanStart)));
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
            (ILocalReferenceOperation or IParameterReferenceOperation, ILocalReferenceOperation or IParameterReferenceOperation)
                => Variable(SkipConversions(pattern)) is { } left && IsSame(bindings.SubjectLocal(left), Variable(SkipConversions(subject))) ? [bindings] : [],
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
            (IBlockOperation left, _) => MatchAll(BodyOf(left), SkipConversions(subject) is IBlockOperation right ? BodyOf(right) : [subject], bindings),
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
            from candidate in step is IInstanceReferenceOperation ? BaseTypesAndSelf(step.Type) : Enumerable.Repeat(step.Type, 1)
            let unified = type.SpecialType is SpecialType.System_Void ? bindings
                : Unify(type, candidate, bindings) ?? (IsReferenceConvertible(subject.SemanticModel, candidate, type) ? bindings : null)
            where unified is not null
            select (Value: step, Bindings: unified)).FirstOrDefault() is { Bindings: { } typed, Value: var value }
            && CanMove(value)
            && !value.DescendantsAndSelf().Select(Variable).OfType<ISymbol>()
                .Any(variable => bindings.Locals.Values.Contains(variable, SymbolEqualityComparer.Default) && !parameters.Contains(variable, SymbolEqualityComparer.Default))
            ? bindings.Operands.TryGetValue(parameter.Ordinal, out Operand earlier)
                ? earlier.Matches(value, parameters) ? [typed] : []
                : [typed with { Operands = typed.Operands.Add(parameter.Ordinal, new(value, parameters)) }]
            : [];

    private static bool IsReferenceConvertible(SemanticModel? model, ITypeSymbol? from, ITypeSymbol to)
        => from is not null && model?.Compilation.ClassifyCommonConversion(from, to) is { IsImplicit: true, IsReference: true };

    private static bool CanMove(IOperation value)
        => value.DescendantsAndSelf().All(operation => operation.Syntax is not BaseExpressionSyntax
            && (operation is not IConditionalAccessInstanceOperation
                || Iterate(operation.Parent, static outer => outer.Parent).TakeWhile(outer => outer != value.Parent).Any(static outer => outer is IConditionalAccessOperation)));

    private static (BinaryOperatorKind Kind, IOperation Left, IOperation Right)? NormalizeComparison(IBinaryOperation binary)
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

    private ImmutableArray<Fragment> FragmentsOf(Bindings match, CancellationToken token) {
        SourceText text = Replacement.SyntaxTree.GetText(token);
        ImmutableArray<(int Start, int End, Fragment Fragment)> uses = [
            .. (from row in ReplacementUses
                let operand = match.Operands[row.Key]
                from use in row
                let access = operand.IsImplicitThis && use.Parent is MemberAccessExpressionSyntax member && member.Expression == use ? member : null
                select (use.SpanStart, access?.Name.SpanStart ?? use.Span.End,
                    operand.IsImplicitThis ? new Fragment(access is null ? "this" : "") : new Fragment(operand.LambdaHead, operand.Value.Syntax)))
                .Concat(
                    from name in Replacement.Body.DescendantNodesAndSelf().OfType<IdentifierNameSyntax>()
                    where !name.IsVar && !(name.Parent is MemberAccessExpressionSyntax access && access.Name == name)
                    let type = replacementLambda.SemanticModel?.GetSymbolInfo(name, token).Symbol as ITypeSymbol
                    where type is not null
                    select (name.SpanStart, name.Span.End, new Fragment("", Type: match.Substitute(type, owner))))
                .OrderBy(static use => use.SpanStart),
        ];
        return [
            .. uses.Select((row, index) => row.Fragment with {
                Literal = text.ToString(TextSpan.FromBounds(index is 0 ? Replacement.Body.SpanStart : uses[index - 1].End, row.Start)) + row.Fragment.Literal,
            }),
            new(text.ToString(TextSpan.FromBounds(uses.IsEmpty ? Replacement.Body.SpanStart : uses[^1].End, Replacement.Body.Span.End))),
        ];
    }

    private static Edit Render(SyntaxNode site, ImmutableArray<Fragment> fragments)
        => new(
            site.GetLocation(),
            string.Concat(fragments.Select(static fragment => fragment.Literal + (fragment.Operand is null ? "" : Edit.Operand.ToString()) + (fragment.Type is null ? "" : Edit.Type.ToString()))),
            [.. fragments.Select(static fragment => fragment.Operand?.GetLocation()).OfType<Location>()]) { Types = [.. fragments.Select(static fragment => fragment.Type).OfType<ITypeSymbol>()] };

    private static string OnOneLine(string code) => string.Join(" ", code.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public abstract class TemplateAnalyzer(params DiagnosticDescriptor[] rules) : CompilationStartAnalyzer(rules) {
    internal sealed override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ILookup<bool, BoundTemplate> templates = TemplateRows.Bind(host, token).ToLookup(static template => TargetSymbol(template.Root) is not null);
        ILookup<ISymbol, BoundTemplate> members = templates[true].ToLookup(static template => OriginalDeclaration(TargetSymbol(template.Root)!), SymbolEqualityComparer.Default);
        ILookup<(OperationKind, BinaryOperatorKind, SpecialType, int), BoundTemplate> shapes = templates[false].ToLookup(static template => KeyOf(template.Root));
        bool needsConstant = templates[false].All(static template => HasConstantOperand(template.Root) && Combination.Of(template.Root) is null or { Terms.Length: 1 });
        IEnumerable<BoundTemplate> TemplatesFor(IOperation operation) => TargetSymbol(operation) is { } target ? members[OriginalDeclaration(target)] : shapes[KeyOf(operation)];
        IEnumerable<Diagnostic> Find(IEnumerable<BoundTemplate> candidates, IOperation operation, CancellationToken cancellation)
            => operation is { ConstantValue.HasValue: false, IsImplicit: false } && operation.Type is not IErrorTypeSymbol
                && candidates.Select(template => template.Find(operation, host, cancellation)).FirstOrDefault(static finding => finding is not null) is { } finding
                && !(ExplicitParent(operation) is IUnaryOperation { IsImplicit: false, ConstantValue.HasValue: false } parent
                    && TemplatesFor(parent).Any(template => template.Covers(parent, finding.Descriptor)))
                    ? [finding]
                    : [];

        return [
            .. members.Select(rows => new AnalyzerAction.MemberReference(
                [TargetSymbol(rows.First().Root)!], (operation, analysis) => Find(rows, operation, analysis.CancellationToken))),
            new AnalyzerAction.Operation([.. templates[false].SelectMany(static template => KindsOf(template.Root)).Distinct()], (operation, analysis)
                => (!needsConstant || HasConstantOperand(operation)) && !IsCombinationOperand(operation) ? Find(shapes[KeyOf(operation)], operation, analysis.CancellationToken) : []),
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
        => Combination.OperatorOf(operation) is { } combining && operation.Parent is { ConstantValue.HasValue: false } parent && Combination.OperatorOf(parent) == combining;

    private static (OperationKind Kind, BinaryOperatorKind Operator, SpecialType Type, int Width) KeyOf(IOperation operation)
        => Combination.OperatorOf(operation) is { } combining
            ? (OperationKind.Binary, combining, operation.Type?.SpecialType ?? SpecialType.None, 0)
            : (operation.Kind, BinaryOperatorKind.None, SpecialType.None, operation.ChildOperations.Count);
}
