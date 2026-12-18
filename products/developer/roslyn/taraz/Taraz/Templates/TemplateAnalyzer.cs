using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct Operand(IOperation Value, ImmutableArray<ISymbol> Over) {
    internal bool Implied => Value is IInstanceReferenceOperation { IsImplicit: true };

    internal bool Matches(IOperation value, ImmutableArray<ISymbol> over) => Over.SequenceEqual(over, SymbolEqualityComparer.Default) && OperationShape.Equivalent(Value, value);

    internal string Prefix
        => Over switch {
            [] => "",
            [var only] => $"{Modifier(only)}{Rewrite.Identifier(only)} => ",
            [var first, ..] => $"{Modifier(first)}({string.Join(", ", Over.Select(Rewrite.Identifier))}) => ",
        };

    private static string Modifier(ISymbol variable) => variable.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.AnonymousFunction, IsStatic: true } ? "static " : "";
}

internal readonly record struct Piece(string Literal, SyntaxNode? Operand = null, ITypeSymbol? Type = null) {
    public override string ToString() => Literal + Operand + Type?.ToDisplayString(SymbolDisplayFormat.MinimallyQualifiedFormat);
}

internal sealed record Bindings(
    ImmutableDictionary<int, Operand> Operands,
    ImmutableDictionary<int, ITypeSymbol> Types,
    ImmutableDictionary<ISymbol, ISymbol> Locals) {
    internal static readonly Bindings s_empty = new([], [], ImmutableDictionary.Create<ISymbol, ISymbol>(SymbolEqualityComparer.Default));

    internal ISymbol Mapped(ISymbol symbol) => Locals.TryGetValue(symbol, out ISymbol? mapped) ? mapped : symbol;

    internal ITypeSymbol Substituted(ITypeSymbol type, IMethodSymbol owner)
        => type is ITypeParameterSymbol { Ordinal: var ordinal } && IsSame(type.ContainingSymbol, owner) && Types.TryGetValue(ordinal, out ITypeSymbol? actual) ? actual : type;
}

internal sealed class BoundTemplate(DiagnosticDescriptor rule, IMethodSymbol owner, IAnonymousFunctionOperation written, IAnonymousFunctionOperation wanted) {

    // --- [ROOTS]

    private ILookup<int, SyntaxNode> Replaced { get; } = Uses(written);

    private ILookup<int, SyntaxNode> Placed { get; } = Uses(wanted);

    private ImmutableArray<IOperation> Steps { get; } = Body(written.Body);

    private bool Expression { get; } = written.Syntax is LambdaExpressionSyntax { ExpressionBody: not null };

    private int? _anchor;

    private int Anchor => _anchor ??= Steps.TakeWhile(static step => step is IVariableDeclarationGroupOperation).Count();

    private LambdaExpressionSyntax Wanted { get; } = (LambdaExpressionSyntax)wanted.Syntax;

    private ImmutableArray<ISymbol> Required { get; } = [
        .. wanted.Body.Descendants().Select(TargetSymbol).OfType<ISymbol>().Where(static member => member is not IMethodSymbol { MethodKind: MethodKind.DelegateInvoke })
            .Select(OriginalDeclaration).Distinct(SymbolEqualityComparer.Default),
    ];

    internal IOperation Root
        => field ??= Expression ? SingleOperation(written.Body)! : Steps[Anchor] is IExpressionStatementOperation { Operation: var called } ? SkipConversions(called) : Steps[Anchor];

    internal bool Complete => (Expression ? SingleOperation(written.Body) is not null : Anchor < Steps.Length) && Placed.All(use => Replaced.Contains(use.Key));

    internal static bool Resolved(IAnonymousFunctionOperation lambda)
        => lambda.Syntax is LambdaExpressionSyntax && lambda.Symbol.Parameters.All(static parameter => parameter.Type is not IErrorTypeSymbol)
            && !lambda.Descendants().Any(static held => held is IInvalidOperation || held.Type is IErrorTypeSymbol);

    private static ILookup<int, SyntaxNode> Uses(IAnonymousFunctionOperation lambda)
        => lambda.Body.Descendants().OfType<IParameterReferenceOperation>().Where(read => IsSame(read.Parameter.ContainingSymbol, lambda.Symbol))
            .ToLookup(static read => read.Parameter.Ordinal, static read => read.Syntax);

    // --- [FINDINGS]

    internal bool Covers(IOperation subject, DiagnosticDescriptor descriptor) => rule.Equals(descriptor) && Expression && Matches(Root, subject, Bindings.s_empty).Any(Sound);

    internal Diagnostic? Find(IOperation subject, CompilationStart host, CancellationToken token)
        => subject.SemanticModel is { } model && (Expression ? Whole(subject, token) : Run(subject, token)) is { } found
            && !IsCapturedAsSyntax(subject, host) && !subject.Descendants().Any(static held => held is IInvalidOperation || held.Type is IErrorTypeSymbol)
            ? rule.With(
                Location.Create(subject.Syntax.SyntaxTree, TextSpan.FromBounds(found.Sites[0].SpanStart, found.Sites[^1].Span.End)), model,
                [Edits.Replace(found.Sites[0], Rendered(found.Text)) with { Members = Required }, .. found.Sites.Skip(1).Select(site => Edits.Remove(site, token))], token,
                Shown(string.Join(" ", found.Sites.Select(static site => site.ToString()))),
                Shown(string.Concat(found.Text)))
            : null;

    private (ImmutableArray<SyntaxNode> Sites, ImmutableArray<Piece> Text)? Whole(IOperation subject, CancellationToken token)
        => Matches(Root, subject, Bindings.s_empty).FirstOrDefault(Sound) is { } match ? ([subject.Syntax], Pieces(match, token)) : null;

    private (ImmutableArray<SyntaxNode> Sites, ImmutableArray<Piece> Text)? Run(IOperation subject, CancellationToken token) {
        ILocalSymbol? returned = Steps is [.., IReturnOperation { ReturnedValue: { } value }] ? (SkipConversions(value) as ILocalReferenceOperation)?.Local : null;
        ImmutableArray<IOperation> pattern = returned is null ? Steps : Steps.RemoveAt(Steps.Length - 1);
        IOperation statement = subject.Parent is IExpressionStatementOperation expression ? expression : subject;
        ImmutableArray<IOperation> siblings = statement.Parent is IBlockOperation block ? block.Operations : [];
        int start = siblings.IndexOf(statement) - Anchor;
        ImmutableArray<IOperation> window = start < 0 ? [] : [.. siblings.Skip(start).Take(pattern.Length)];
        if (window.IsEmpty || Sequence(pattern, window, Bindings.s_empty).FirstOrDefault(Sound) is not { } match) return null;

        ISymbol? kept = returned is null ? null : match.Mapped(returned);
        if (returned is not null && IsSame(kept, returned)) return null;
        ImmutableArray<SyntaxNode> sites = [.. window.Select(static step => step.Syntax)];
        return siblings.Except(window).SelectMany(static outside => outside.DescendantsAndSelf())
                .Any(outside => Variable(outside) is { } read && !IsSame(read, kept) && match.Locals.Values.Contains(read, SymbolEqualityComparer.Default)) ? null
            : siblings.Skip(start + pattern.Length).FirstOrDefault() is IReturnOperation { ReturnedValue: ILocalReferenceOperation { Local: var result } } closing
                && IsSame(result, kept)
                ? (sites.Add(closing.Syntax), [new("return "), .. Pieces(match, token), new(";")])
            : kept is ILocalSymbol { DeclaringSyntaxReferences: [var declared, ..] }
                && declared.GetSyntax(token).Parent is VariableDeclarationSyntax { Type: var type }
                ? (sites, [new("", type), new($" {Rewrite.Identifier(kept)} = "), .. Pieces(match, token), new(";")])
            : (sites, [new(returned is null && Steps is [.., IReturnOperation] ? "return " : ""), .. Pieces(match, token), new(";")]);
    }

    private bool Sound(Bindings match) {
        if (Placed.Any(row => !match.Operands.ContainsKey(row.Key))) return false;

        ImmutableArray<int> evaluated = [.. match.Operands.Where(static pair => pair.Value.Over.IsEmpty).Select(static pair => pair.Key)];
        bool Deferred(SyntaxNode use)
            => use.Ancestors().TakeWhile(node => node != written.Syntax && node != Wanted)
                .Any(node => node is AnonymousFunctionExpressionSyntax or LocalFunctionStatementSyntax or ForStatementSyntax or WhileStatementSyntax
                    or DoStatementSyntax or ConditionalExpressionSyntax or SwitchExpressionArmSyntax
                    || (node is CommonForEachStatementSyntax loop && !loop.Expression.Span.Contains(use.Span)));
        return evaluated.All(ordinal => IsSideEffectFree(match.Operands[ordinal].Value))
            || (evaluated.All(ordinal => Replaced[ordinal].Count() is 1 && Placed[ordinal].Count() is 1
&& !Replaced[ordinal].Concat(Placed[ordinal]).Any(Deferred))
                && evaluated.OrderBy(ordinal => match.Operands[ordinal].Value.Syntax.SpanStart)
                    .SequenceEqual(evaluated.OrderBy(ordinal => Placed[ordinal].First().SpanStart)));
    }

    // --- [MATCHING]

    private IEnumerable<Bindings> Matches(IOperation pattern, IOperation subject, Bindings held)
        => (SkipConversions(pattern), SkipConversions(subject)) switch {
            (IParameterReferenceOperation { Parameter: var parameter }, _) when IsSame(parameter.ContainingSymbol, written.Symbol)
                => Bound(parameter, parameter.Type, subject, [], held),
            (IInvocationOperation {
                TargetMethod: { MethodKind: MethodKind.DelegateInvoke, ReturnType: var type },
                Instance: IParameterReferenceOperation { Parameter: var function },
                Arguments: var over,
            }, _) when IsSame(function.ContainingSymbol, written.Symbol)
                => Invoked(function, type, subject, [
                    .. over.Select(static argument => Variable(SkipConversions(argument.Value))).OfType<ISymbol>()
                        .Select(held.Mapped),
                ], held),
            _ when pattern.ConstantValue is { HasValue: true, Value: var expected }
                => subject.ConstantValue is { HasValue: true, Value: var actual } && Equals(OperationShape.Literal(expected), OperationShape.Literal(actual))
                    && Unified(pattern.Type, subject.Type, held) is { } literal ? [literal] : [],
            (var left, var right) when Combination.Of(left) is { } terms
                => Combination.Of(right) is { } found && found.Covers(terms) && Unified(left.Type, right.Type, held) is { } typed
                    ? Assigned(terms.Terms, found, typed) : [],
            (IBinaryOperation left, IBinaryOperation right) when Compared(left) is { } expected
                => Compared(right) is { } actual && expected.Kind == actual.Kind
                    ? Sequence([expected.Left, expected.Right], [actual.Left, actual.Right], held)
                        .Concat(expected.Kind is BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals
                            ? Sequence([expected.Left, expected.Right], [actual.Right, actual.Left], held) : [])
                    : [],
            (ILocalReferenceOperation or IParameterReferenceOperation, ILocalReferenceOperation or IParameterReferenceOperation)
                => Variable(SkipConversions(pattern)) is { } left && IsSame(held.Mapped(left), Variable(SkipConversions(subject))) ? [held] : [],
            (IInvocationOperation left, IInvocationOperation right)
                => (left.Instance is null) == (right.Instance is null) && Unified(left.TargetMethod, right.TargetMethod, held) is { } typed
                    ? Sequence([.. Optional(left.Instance), .. Ordered(left.Arguments)], [.. Optional(right.Instance), .. Ordered(right.Arguments)], typed) : [],
            (IObjectCreationOperation left, IObjectCreationOperation right)
                => (left.Initializer is null) == (right.Initializer is null) && Unified(left.Constructor, right.Constructor, held) is { } typed
                    ? Sequence([.. Ordered(left.Arguments), .. Optional(left.Initializer)], [.. Ordered(right.Arguments), .. Optional(right.Initializer)], typed) : [],
            (IMemberReferenceOperation left, IMemberReferenceOperation right)
                => left.Kind == right.Kind && (left.Instance is null) == (right.Instance is null) && Unified(left.Member, right.Member, held) is { } typed
                    ? Sequence(
                        [.. Optional(left.Instance), .. Ordered((left as IPropertyReferenceOperation)?.Arguments ?? [])],
                        [.. Optional(right.Instance), .. Ordered((right as IPropertyReferenceOperation)?.Arguments ?? [])], typed)
                    : [],
            (IAnonymousFunctionOperation left, IAnonymousFunctionOperation right)
                => left.Symbol.IsAsync == right.Symbol.IsAsync && left.Symbol.RefKind == right.Symbol.RefKind
                    && left.Symbol.Parameters.Select(static parameter => parameter.RefKind).SequenceEqual(right.Symbol.Parameters.Select(static parameter => parameter.RefKind))
                    ? Lambdas(left, right, Renamed(left.Symbol, right.Symbol, held)) : [],
            (IVariableDeclaratorOperation left, IVariableDeclaratorOperation right)
                => left.Symbol.RefKind == right.Symbol.RefKind && Unified(left.Symbol.Type, right.Symbol.Type, held) is { } typed
                    ? Sequence([.. left.ChildOperations], [.. right.ChildOperations], typed with { Locals = typed.Locals.SetItem(left.Symbol, right.Symbol) }) : [],
            (IBlockOperation left, _) => Sequence(Body(left), SkipConversions(subject) is IBlockOperation right ? Body(right) : [subject], held),
            (var left, IBlockOperation { Operations: [var only] }) when left is not IBlockOperation => Matches(left, only, held),
            (IReturnOperation { ReturnedValue: { } left }, IReturnOperation { ReturnedValue: { } right }) => Matches(left, right, held),
            (var left, var right)
                => OperationShape.Of(left, static _ => null, excluded: null) is { Kind: not OperationKind.None } expected && OperationShape.Of(right, static _ => null, excluded: null) is var actual
                && expected.Kind == actual.Kind && Equals(expected.Detail, actual.Detail) && (expected.Member is null) == (actual.Member is null)
                && Unified(left.Type, right.Type, held) is { } typed && (expected.Member is null ? typed : Unified(expected.Member, actual.Member, typed)) is { } member
                    ? Sequence([.. left.ChildOperations], [.. right.ChildOperations], member) : [],
        };

    private IEnumerable<Bindings> Lambdas(IAnonymousFunctionOperation pattern, IAnonymousFunctionOperation subject, Bindings held)
        => SingleOperation(pattern.Body) is IInvocationOperation { TargetMethod.MethodKind: MethodKind.DelegateInvoke } whole && SingleOperation(subject.Body) is null
            ? Matches(whole, subject.Body, held)
            : Sequence(Body(pattern.Body), Body(subject.Body), held);

    private IEnumerable<Bindings> Invoked(IParameterSymbol function, ITypeSymbol type, IOperation subject, ImmutableArray<ISymbol> over, Bindings held)
        => (SkipConversions(subject) is IInvocationOperation { TargetMethod.MethodKind: MethodKind.DelegateInvoke, Instance: { } target, Arguments: var given } && IsSideEffectFree(target)
            && Ordered(given).Select(static value => Variable(SkipConversions(value))).SequenceEqual(over, SymbolEqualityComparer.Default)
                ? Bound(function, function.Type, target, [], held)
                : [])
            .Concat(Bound(function, type, subject, over, held));

    private static Bindings Renamed(IMethodSymbol pattern, IMethodSymbol subject, Bindings held)
        => held with { Locals = held.Locals.SetItems(pattern.Parameters.Zip(subject.Parameters, static (left, right) => new KeyValuePair<ISymbol, ISymbol>(left, right))) };

    private static ImmutableArray<IOperation> Optional(IOperation? operation) => operation is null ? [] : [operation];

    private static IEnumerable<IOperation> Ordered(ImmutableArray<IArgumentOperation> arguments)
        => arguments.OrderBy(static argument => argument.Parameter?.Ordinal).Select(static argument => argument.Value);

    private static ImmutableArray<IOperation> Body(IBlockOperation block) => [.. block.Operations.Where(static step => step is not IReturnOperation { ReturnedValue: null, IsImplicit: true })];

    private IEnumerable<Bindings> Sequence(ImmutableArray<IOperation> pattern, ImmutableArray<IOperation> subject, Bindings held)
        => pattern.Length == subject.Length
            ? pattern.Zip(subject, static (left, right) => (left, right)).Aggregate(Enumerable.Repeat(held, 1),
                (matches, pair) => matches.SelectMany(match => Matches(pair.left, pair.right, match)))
            : [];

    private IEnumerable<Bindings> Assigned(ImmutableArray<(IOperation Term, bool Inverse)> pattern, Combination subject, Bindings held) {
        bool commutes = subject.Commutes;
        IEnumerable<Bindings> Pair(int index, ImmutableArray<(IOperation Term, bool Inverse)> remaining, Bindings match)
            => remaining.IsEmpty ? [match]
                : from at in Enumerable.Range(0, commutes ? remaining.Length : 1)
                  where remaining[at].Inverse == pattern[index].Inverse
                  from next in Matches(pattern[index].Term, remaining[at].Term, match)
                  from result in Pair(index + 1, remaining.RemoveAt(at), next)
                  select result;
        return Pair(0, subject.Terms, held);
    }

    private IEnumerable<Bindings> Bound(IParameterSymbol parameter, ITypeSymbol type, IOperation subject, ImmutableArray<ISymbol> over, Bindings held)
        => (from step in Iterate(subject, static held => held is IConversionOperation { IsImplicit: true, OperatorMethod: null } conversion ? conversion.Operand : null)
            from candidate in step is IInstanceReferenceOperation ? BaseTypesAndSelf(step.Type) : Enumerable.Repeat(step.Type, 1)
            let unified = type.SpecialType is SpecialType.System_Void ? held
                : Unified(type, candidate, held) ?? (Widened(subject.SemanticModel, candidate, type) ? held : null)
            where unified is not null
            select (Value: step, Typed: unified)).FirstOrDefault() is { Typed: { } typed, Value: var value }
            && Detachable(value)
            && !value.DescendantsAndSelf().Select(Variable).OfType<ISymbol>()
                .Any(read => held.Locals.Values.Contains(read, SymbolEqualityComparer.Default) && !over.Contains(read, SymbolEqualityComparer.Default))
            ? held.Operands.TryGetValue(parameter.Ordinal, out Operand earlier)
                ? earlier.Matches(value, over) ? [typed] : []
                : [typed with { Operands = typed.Operands.Add(parameter.Ordinal, new(value, over)) }]
            : [];

    private static bool Widened(SemanticModel? model, ITypeSymbol? from, ITypeSymbol to)
        => from is not null && model?.Compilation.ClassifyCommonConversion(from, to) is { IsImplicit: true, IsReference: true };

    private static bool Detachable(IOperation value)
        => value.DescendantsAndSelf().All(held => held.Syntax is not BaseExpressionSyntax
            && (held is not IConditionalAccessInstanceOperation
                || Iterate(held.Parent, static outer => outer.Parent).TakeWhile(outer => outer != value.Parent).Any(static outer => outer is IConditionalAccessOperation)));

    private static (BinaryOperatorKind Kind, IOperation Left, IOperation Right)? Compared(IBinaryOperation binary)
        => binary.OperatorMethod is not null || binary.IsLifted ? null : binary.OperatorKind switch {
            BinaryOperatorKind.GreaterThan => (BinaryOperatorKind.LessThan, binary.RightOperand, binary.LeftOperand),
            BinaryOperatorKind.GreaterThanOrEqual => (BinaryOperatorKind.LessThanOrEqual, binary.RightOperand, binary.LeftOperand),
            var kind and (BinaryOperatorKind.LessThan or BinaryOperatorKind.LessThanOrEqual or BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals)
                => (kind, binary.LeftOperand, binary.RightOperand),
            _ => null,
        };

    // --- [TYPES]

    private Bindings? Unified(ISymbol? pattern, ISymbol? subject, Bindings held)
        => pattern is ITypeSymbol type ? Unified(type, subject as ITypeSymbol, held)
            : pattern is null || subject is null || !OverriddenMembersAndSelf(subject).Any(member => IsSame(pattern, member))
                || Unified(pattern.ContainingType?.TypeArguments ?? [], subject.ContainingType?.TypeArguments ?? [], held) is not { } outer ? null
            : (pattern, subject) is (IMethodSymbol left, IMethodSymbol right) ? Unified(left.TypeArguments, right.TypeArguments, outer)
            : outer;

    private Bindings? Unified(ImmutableArray<ITypeSymbol> pattern, ImmutableArray<ITypeSymbol> subject, Bindings held)
        => pattern.Length == subject.Length
            ? pattern.Zip(subject, static (left, right) => (left, right))
                .Aggregate((Bindings?)held, (found, row) => found is null ? null : Unified(row.left, row.right, found))
            : null;

    private Bindings? Unified(ITypeSymbol? pattern, ITypeSymbol? subject, Bindings held)
        => (pattern, subject) switch {
            (IErrorTypeSymbol, _) or (_, IErrorTypeSymbol) => null,
            (null, null) => held,
            (ITypeParameterSymbol { Ordinal: var ordinal } type, { } actual) when IsSame(type.ContainingSymbol, owner)
                => !held.Types.TryGetValue(ordinal, out ITypeSymbol? earlier) ? held with { Types = held.Types.Add(ordinal, actual) }
                    : SymbolEqualityComparer.Default.Equals(earlier, actual) ? held
                    : null,
            (INamedTypeSymbol { IsGenericType: true } left, INamedTypeSymbol right)
                => IsSame(left, right) && Unified(left.ContainingType, right.ContainingType, held) is { } outer ? Unified(left.TypeArguments, right.TypeArguments, outer) : null,
            (IArrayTypeSymbol left, IArrayTypeSymbol right) => left.Rank == right.Rank ? Unified(left.ElementType, right.ElementType, held) : null,
            _ => SymbolEqualityComparer.Default.Equals(pattern, subject) ? held : null,
        };

    // --- [RENDERING]

    private ImmutableArray<Piece> Pieces(Bindings match, CancellationToken token) {
        SourceText text = Wanted.SyntaxTree.GetText(token);
        ImmutableArray<(int Start, int End, Piece Held)> uses = [
            .. (from row in Placed
                let operand = match.Operands[row.Key]
                from use in row
                let access = operand.Implied && use.Parent is MemberAccessExpressionSyntax member && member.Expression == use ? member : null
                select (use.SpanStart, access?.Name.SpanStart ?? use.Span.End,
                    operand.Implied ? new Piece(access is null ? "this" : "") : new Piece(operand.Prefix, operand.Value.Syntax)))
                .Concat(
                    from name in Wanted.Body.DescendantNodesAndSelf().OfType<IdentifierNameSyntax>()
                    where !name.IsVar && !(name.Parent is MemberAccessExpressionSyntax access && access.Name == name)
                    let type = wanted.SemanticModel?.GetSymbolInfo(name, token).Symbol as ITypeSymbol
                    where type is not null
                    select (name.SpanStart, name.Span.End, new Piece("", Type: match.Substituted(type, owner))))
                .OrderBy(static use => use.SpanStart),
        ];
        return [
            .. uses.Select((row, index) => row.Held with {
                Literal = text.ToString(TextSpan.FromBounds(index is 0 ? Wanted.Body.SpanStart : uses[index - 1].End, row.Start)) + row.Held.Literal,
            }),
            new(text.ToString(TextSpan.FromBounds(uses.IsEmpty ? Wanted.Body.SpanStart : uses[^1].End, Wanted.Body.Span.End))),
        ];
    }

    private static Rewrite Rendered(ImmutableArray<Piece> pieces) {
        Rewrite text = new(pieces.Sum(static piece => piece.Literal.Length), pieces.Length);
        foreach ((string literal, SyntaxNode? operand, ITypeSymbol? type) in pieces) {
            text.AppendLiteral(literal);
            if (operand is not null) text.AppendFormatted(operand);
            if (type is not null) text.AppendFormatted(type);
        }

        return text;
    }

    private static string Shown(string code) => string.Join(" ", code.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public abstract class TemplateAnalyzer(params DiagnosticDescriptor[] rules) : CompilationStartAnalyzer(rules) {
    internal sealed override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ILookup<bool, BoundTemplate> templates = TemplateRows.Bound(host, token).ToLookup(static template => TargetSymbol(template.Root) is not null);
        ILookup<ISymbol, BoundTemplate> members = templates[true].ToLookup(static template => OriginalDeclaration(TargetSymbol(template.Root)!), SymbolEqualityComparer.Default);
        ILookup<(OperationKind, BinaryOperatorKind, SpecialType, int), BoundTemplate> shapes = templates[false].ToLookup(static template => Key(template.Root));
        bool folds = templates[false].All(static template => Folds(template.Root) && Combination.Of(template.Root) is null or { Terms.Length: 1 });
        IEnumerable<BoundTemplate> Rows(IOperation operation) => TargetSymbol(operation) is { } target ? members[OriginalDeclaration(target)] : shapes[Key(operation)];
        void Report(IEnumerable<BoundTemplate> candidates, IOperation operation, OperationAnalysisContext analysis) {
            if (operation is not { ConstantValue.HasValue: false, IsImplicit: false } || operation.Type is IErrorTypeSymbol) return;
            foreach (BoundTemplate template in candidates) {
                analysis.CancellationToken.ThrowIfCancellationRequested();
                if (template.Find(operation, host, analysis.CancellationToken) is not { } finding) continue;
                if (ExplicitParent(operation) is IUnaryOperation { IsImplicit: false, ConstantValue.HasValue: false } parent
                    && Rows(parent).Any(outer => outer.Covers(parent, finding.Descriptor))) return;
                analysis.ReportDiagnostic(finding);
                return;
            }
        }

        return [
            .. members.Select(rows => new AnalyzerAction.MemberReference([TargetSymbol(rows.First().Root)!], (operation, analysis) => Report(rows, operation, analysis))),
            new AnalyzerAction.Operation([.. templates[false].SelectMany(static template => Kinds(template.Root)).Distinct()], (operation, analysis) => {
                if ((!folds || Folds(operation)) && !Nested(operation)) Report(shapes[Key(operation)], operation, analysis);
            }),
        ];
    }

    private static IEnumerable<OperationKind> Kinds(IOperation root) => Combination.FamilyOf(root) is BinaryOperatorKind.Add ? [OperationKind.Binary, OperationKind.Unary] : [root.Kind];

    private static bool Folds(IOperation operation)
        => operation switch {
            IBinaryOperation { LeftOperand.ConstantValue.HasValue: true } or IBinaryOperation { RightOperand.ConstantValue.HasValue: true } => true,
            IBinaryOperation => false,
            IUnaryOperation { Operand: var inner } => Folds(SkipConversions(inner)),
            _ => true,
        };

    private static bool Nested(IOperation operation)
        => Combination.FamilyOf(operation) is { } family && operation.Parent is { ConstantValue.HasValue: false } parent && Combination.FamilyOf(parent) == family;

    private static (OperationKind Kind, BinaryOperatorKind Family, SpecialType Type, int Width) Key(IOperation operation)
        => Combination.FamilyOf(operation) is { } family
            ? (OperationKind.Binary, family, operation.Type?.SpecialType ?? SpecialType.None, 0)
            : (operation.Kind, BinaryOperatorKind.None, SpecialType.None, operation.ChildOperations.Count);

}
