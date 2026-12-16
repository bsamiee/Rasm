using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Analyzers;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Operand(IOperation Value, ImmutableArray<ISymbol> Over);

internal sealed record Bindings(ImmutableDictionary<int, Operand> Operands, ImmutableDictionary<int, ITypeSymbol> Types, ImmutableDictionary<ISymbol, ISymbol> Locals) {
    internal static readonly Bindings s_empty = new([], [], ImmutableDictionary.Create<ISymbol, ISymbol>(SymbolEqualityComparer.Default));
}

internal sealed class Template(DiagnosticDescriptor rule, IMethodSymbol owner, IAnonymousFunctionOperation written, LambdaExpressionSyntax wanted, SemanticModel model, CancellationToken token) {
    private DiagnosticDescriptor Rule { get; } = rule;

    private IMethodSymbol Owner { get; } = owner;

    private IAnonymousFunctionOperation Written { get; } = written;

    private LambdaExpressionSyntax Wanted { get; } = wanted;

    // --- [ROOTS]

    private ILookup<int, SyntaxNode> Replaced { get; } = Uses(written.Syntax, model, token);

    private ILookup<int, SyntaxNode> Placed { get; } = Uses(wanted, model, token);

    private ImmutableArray<IOperation> Steps { get; } = [.. written.Body.Operations.Where(static step => step is not IReturnOperation { ReturnedValue: null })];

    private bool Expression => Written.Syntax is LambdaExpressionSyntax { ExpressionBody: not null };

    private int Anchor => Steps.Select(static (step, index) => (step, index)).First(static row => row.step is not IVariableDeclarationGroupOperation).index;

    internal IOperation Root => Expression ? Sole(Written.Body)! : Steps[Anchor] is IExpressionStatementOperation { Operation: var called } ? Stripped(called) : Steps[Anchor];

    private IOperation? Pattern { get; } = model.GetOperation(wanted, token);

    internal bool Complete => Resolved(Written) && Resolved(Pattern) && Placed.All(use => Replaced.Contains(use.Key));

    private static bool Resolved(IOperation? lambda)
        => lambda?.Descendants().Any(static held => held.Kind is OperationKind.Invalid || held.Type is IErrorTypeSymbol) is false;

    // --- [FINDINGS]

    internal Diagnostic? Find(IOperation subject, Host host, CancellationToken token)
        => subject.SemanticModel is { } model && (Expression ? Whole(subject, token) : Run(subject, token)) is { } found && !Quoted(subject, host)
            ? Rule.With(
                Location.Create(subject.Syntax.SyntaxTree, TextSpan.FromBounds(found.Sites[0].SpanStart, found.Sites[^1].Span.End)), model,
                [Edits.Replace(found.Sites[0], Rendered(found.Text)), .. found.Sites.Skip(1).Select(site => Edits.Remove(site, token))], token,
                Shown(string.Join(" ", found.Sites.Select(static site => site.ToString()))),
                Shown(string.Concat(found.Text.Select(static piece => piece.Literal + piece.Operand?.ToString()))))
            : null;

    private (ImmutableArray<SyntaxNode> Sites, ImmutableArray<(string Literal, SyntaxNode? Operand)> Text)? Whole(IOperation subject, CancellationToken token)
        => Matches(Root, subject, Bindings.s_empty).FirstOrDefault(Sound) is { } match ? ([subject.Syntax], Pieces(match, token)) : null;

    private (ImmutableArray<SyntaxNode> Sites, ImmutableArray<(string Literal, SyntaxNode? Operand)> Text)? Run(IOperation subject, CancellationToken token) {
        ILocalSymbol? returned = Steps is [.., IReturnOperation { ReturnedValue: { } value }] ? (Stripped(value) as ILocalReferenceOperation)?.Local : null;
        ImmutableArray<IOperation> pattern = returned is null ? Steps : Steps.RemoveAt(Steps.Length - 1);
        IOperation statement = subject.Parent is IExpressionStatementOperation expression ? expression : subject;
        ImmutableArray<IOperation> siblings = statement.Parent is IBlockOperation block ? block.Operations : [];
        int start = siblings.IndexOf(statement) - Anchor;
        ImmutableArray<IOperation> window = start < 0 ? [] : [.. siblings.Skip(start).Take(pattern.Length)];
        if (window.IsEmpty || Sequence(pattern, window, Bindings.s_empty).FirstOrDefault(Sound) is not { } match) return null;

        ISymbol? kept = returned is null ? null : match.Locals[returned];
        ImmutableArray<SyntaxNode> sites = [.. window.Select(static step => step.Syntax)];
        return siblings.Except(window).SelectMany(static outside => outside.DescendantsAndSelf())
                .Any(outside => Variable(outside) is { } read && !Same(read, kept) && match.Locals.Values.Contains(read, SymbolEqualityComparer.Default)) ? null
            : siblings.Skip(start + pattern.Length).FirstOrDefault() is IReturnOperation { ReturnedValue: ILocalReferenceOperation { Local: var result } } closing
                && Same(result, kept)
                ? (sites.Add(closing.Syntax), [("return ", null), .. Pieces(match, token), (";", null)])
            : kept is ILocalSymbol { DeclaringSyntaxReferences: [var declared, ..], Name: var name }
                && declared.GetSyntax(token).Parent is VariableDeclarationSyntax { Type: var type }
                ? (sites, [("", type), ($" {name} = ", null), .. Pieces(match, token), (";", null)])
            : (sites, [.. Pieces(match, token), (";", null)]);
    }

    private bool Sound(Bindings match) {
        ImmutableArray<int> effects = [.. match.Operands.Where(static row => row.Value.Over.IsEmpty && !Pure(row.Value.Value)).Select(static row => row.Key)];
        return effects.All(ordinal => Replaced[ordinal].Count() is 1 && Placed[ordinal].Count() is 1
                && !Replaced[ordinal].Concat(Placed[ordinal]).Any(static use => use.Ancestors()
                    .TakeWhile(static held => held is not LambdaExpressionSyntax { Parent: ArgumentSyntax { Parent.Parent: BaseObjectCreationExpressionSyntax } })
                    .Any(static held => held is LambdaExpressionSyntax or ForStatementSyntax or WhileStatementSyntax or DoStatementSyntax)))
            && effects.OrderBy(ordinal => Replaced[ordinal].First().SpanStart).SequenceEqual(effects.OrderBy(ordinal => Placed[ordinal].First().SpanStart));
    }

    private static ILookup<int, SyntaxNode> Uses(SyntaxNode lambda, SemanticModel model, CancellationToken token)
        => lambda.DescendantNodes().OfType<IdentifierNameSyntax>()
            .Select(name => (Name: name, Symbol: model.GetSymbolInfo(name, token).Symbol as IParameterSymbol))
            .Where(row => row.Symbol is { } parameter && parameter.DeclaringSyntaxReferences
                .Any(reference => lambda == reference.GetSyntax(token).FirstAncestorOrSelf<LambdaExpressionSyntax>()))
            .ToLookup(static row => row.Symbol!.Ordinal, static row => (SyntaxNode)row.Name);

    // --- [MATCHING]

    internal IEnumerable<Bindings> Matches(IOperation pattern, IOperation subject, Bindings held)
        => (Stripped(pattern), Stripped(subject)) switch {
            (IParameterReferenceOperation { Parameter: var parameter }, _) when Same(parameter.ContainingSymbol, Written.Symbol)
                => Bound(parameter, parameter.Type, subject, [], held),
            (IInvocationOperation {
                TargetMethod: { MethodKind: MethodKind.DelegateInvoke, ReturnType: var type },
                Instance: IParameterReferenceOperation { Parameter: var function },
                Arguments: var over,
            }, _) when Same(function.ContainingSymbol, Written.Symbol)
                => Invoked(function, type, subject, [
                    .. over.Select(static argument => Variable(Stripped(argument.Value))).OfType<ISymbol>()
                        .Select(variable => held.Locals.TryGetValue(variable, out ISymbol? mapped) ? mapped : variable),
                ], held),
            _ when pattern.ConstantValue is { HasValue: true, Value: var expected }
                => subject.ConstantValue is { HasValue: true, Value: var actual } && Equals(expected, actual) ? [held] : [],
            (var left, var right) when Combination.Of(left) is { } terms
                => Combination.Of(right) is { } found && found.Covers(terms, right.Type?.SpecialType) && Unified(left.Type, right.Type, held) is { } typed
                    ? Assigned(terms.Terms, found.Terms, found.Commutes, typed) : [],
            (IBinaryOperation left, IBinaryOperation right) when Compared(left) is { } expected
                => Compared(right) is { } actual && expected.Kind == actual.Kind
                    ? Pairs([expected.Left, expected.Right], [actual.Left, actual.Right], held)
                        .Concat(expected.Kind is BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals
                            ? Pairs([expected.Left, expected.Right], [actual.Right, actual.Left], held) : [])
                    : [],
            (ILocalReferenceOperation or IParameterReferenceOperation, ILocalReferenceOperation or IParameterReferenceOperation)
                => Variable(Stripped(pattern)) is { } left && Same(held.Locals.TryGetValue(left, out ISymbol? mapped) ? mapped : left, Variable(Stripped(subject))) ? [held] : [],
            (IInvocationOperation left, IInvocationOperation right)
                => (left.Instance is null) == (right.Instance is null) && Unified(left.TargetMethod, right.TargetMethod, held) is { } typed
                    ? Pairs([.. Optional(left.Instance), .. Ordered(left.Arguments)], [.. Optional(right.Instance), .. Ordered(right.Arguments)], typed) : [],
            (IObjectCreationOperation left, IObjectCreationOperation right)
                => (left.Initializer is null) == (right.Initializer is null) && Unified(left.Constructor, right.Constructor, held) is { } typed
                    ? Pairs([.. Ordered(left.Arguments), .. Optional(left.Initializer)], [.. Ordered(right.Arguments), .. Optional(right.Initializer)], typed) : [],
            (IMemberReferenceOperation left, IMemberReferenceOperation right)
                => left.Kind == right.Kind && (left.Instance is null) == (right.Instance is null) && Unified(left.Member, right.Member, held) is { } typed
                    ? Pairs(
                        [.. Optional(left.Instance), .. Ordered((left as IPropertyReferenceOperation)?.Arguments ?? [])],
                        [.. Optional(right.Instance), .. Ordered((right as IPropertyReferenceOperation)?.Arguments ?? [])], typed)
                    : [],
            (IAnonymousFunctionOperation left, IAnonymousFunctionOperation right)
                => left.Symbol.Parameters.Length == right.Symbol.Parameters.Length ? Lambdas(left, right, Renamed(left.Symbol, right.Symbol, held)) : [],
            (IVariableDeclaratorOperation left, IVariableDeclaratorOperation right)
                => Unified(left.Symbol.Type, right.Symbol.Type, held) is { } typed
                    ? Pairs([.. left.ChildOperations], [.. right.ChildOperations], typed with { Locals = typed.Locals.SetItem(left.Symbol, right.Symbol) }) : [],
            (IBlockOperation left, _) => Sequence(Body(left), Stripped(subject) is IBlockOperation right ? Body(right) : [subject], held),
            (var left, IBlockOperation { Operations: [var only] }) when left is not IBlockOperation => Matches(left, only, held),
            (IReturnOperation { ReturnedValue: { } left }, IReturnOperation { ReturnedValue: { } right }) => Matches(left, right, held),
            (var left, var right)
                => Shape.Of(left, static _ => null, excluded: null) is { Kind: not OperationKind.None } expected && Shape.Of(right, static _ => null, excluded: null) is var actual
                && expected.Kind == actual.Kind && Equals(expected.Detail, actual.Detail) && (expected.Member is null) == (actual.Member is null)
                && Unified(left.Type, right.Type, held) is { } typed && (expected.Member is null ? typed : Unified(expected.Member, actual.Member, typed)) is { } member
                    ? Pairs([.. left.ChildOperations], [.. right.ChildOperations], member) : [],
        };

    private IEnumerable<Bindings> Lambdas(IAnonymousFunctionOperation pattern, IAnonymousFunctionOperation subject, Bindings held)
        => Sole(pattern.Body) is IInvocationOperation { TargetMethod.MethodKind: MethodKind.DelegateInvoke } whole && Sole(subject.Body) is null
            ? Matches(whole, subject.Body, held)
            : Sequence(Body(pattern.Body), Body(subject.Body), held);

    private IEnumerable<Bindings> Invoked(IParameterSymbol function, ITypeSymbol type, IOperation subject, ImmutableArray<ISymbol> over, Bindings held)
        => (Stripped(subject) is IInvocationOperation { TargetMethod.MethodKind: MethodKind.DelegateInvoke, Instance: { } target, Arguments: var given } && Pure(target)
            && Ordered(given).Select(static value => Variable(Stripped(value))).SequenceEqual(over, SymbolEqualityComparer.Default)
                ? Bound(function, function.Type, target, [], held)
                : [])
            .Concat(Bound(function, type, subject, over, held));

    private static Bindings Renamed(IMethodSymbol pattern, IMethodSymbol subject, Bindings held)
        => held with { Locals = held.Locals.SetItems(pattern.Parameters.Zip(subject.Parameters, static (left, right) => new KeyValuePair<ISymbol, ISymbol>(left, right))) };

    private static ImmutableArray<IOperation> Optional(IOperation? operation) => operation is null ? [] : [operation];

    private static IEnumerable<IOperation> Ordered(ImmutableArray<IArgumentOperation> arguments)
        => arguments.OrderBy(static argument => argument.Parameter?.Ordinal).Select(static argument => argument.Value);

    private static ImmutableArray<IOperation> Body(IBlockOperation block)
        => [.. block.Operations.Where(static step => step is not IReturnOperation { ReturnedValue: null, IsImplicit: true })];

    private IEnumerable<Bindings> Pairs(ImmutableArray<IOperation> pattern, ImmutableArray<IOperation> subject, Bindings held)
        => pattern.Length == subject.Length ? Sequence(pattern, subject, held) : [];

    private IEnumerable<Bindings> Sequence(ImmutableArray<IOperation> pattern, ImmutableArray<IOperation> subject, Bindings held)
        => pattern.Length != subject.Length ? []
            : pattern.IsEmpty ? [held]
            : Matches(pattern[0], subject[0], held).SelectMany(found => Sequence(pattern.RemoveAt(0), subject.RemoveAt(0), found));

    private IEnumerable<Bindings> Assigned(
        ImmutableArray<(IOperation Term, bool Inverse)> pattern, ImmutableArray<(IOperation Term, bool Inverse)> subject, bool commutes, Bindings held)
        => pattern.IsEmpty ? [held] : Enumerable.Range(0, commutes ? subject.Length : 1).Where(index => subject[index].Inverse == pattern[0].Inverse)
            .SelectMany(index => Matches(pattern[0].Term, subject[index].Term, held)
                .SelectMany(found => Assigned(pattern.RemoveAt(0), subject.RemoveAt(index), commutes, found)));

    private IEnumerable<Bindings> Bound(IParameterSymbol parameter, ITypeSymbol type, IOperation subject, ImmutableArray<ISymbol> over, Bindings held)
        => (from step in Chain(subject, static held => held is IConversionOperation { IsImplicit: true, OperatorMethod: null } conversion ? conversion.Operand : null)
            from candidate in step is IInstanceReferenceOperation ? Bases(step.Type) : Enumerable.Repeat(step.Type, 1)
            let unified = type.SpecialType is SpecialType.System_Void ? held
                : Unified(type, candidate, held) ?? (Widened(subject.SemanticModel, candidate, type) ? held : null)
            where unified is not null
            select (Value: step, Typed: unified)).FirstOrDefault() is { Typed: { } typed, Value: var value }
            && Detachable(value)
            && !value.DescendantsAndSelf().Select(Variable).OfType<ISymbol>()
                .Any(read => held.Locals.Values.Contains(read, SymbolEqualityComparer.Default) && !over.Contains(read, SymbolEqualityComparer.Default))
            ? held.Operands.TryGetValue(parameter.Ordinal, out Operand? earlier)
                ? earlier.Over.SequenceEqual(over, SymbolEqualityComparer.Default) && Matches(earlier.Value, value, Bindings.s_empty).Any() ? [typed] : []
                : [typed with { Operands = typed.Operands.Add(parameter.Ordinal, new(value, over)) }]
            : [];

    private static bool Widened(SemanticModel? model, ITypeSymbol? from, ITypeSymbol to)
        => from is not null && model?.Compilation.ClassifyCommonConversion(from, to) is { IsImplicit: true, IsReference: true };

    private static bool Detachable(IOperation value)
        => value.DescendantsAndSelf().All(held => held.Syntax is not BaseExpressionSyntax
            && (held is not IConditionalAccessInstanceOperation
                || Chain(held.Parent, static outer => outer.Parent).TakeWhile(outer => outer != value.Parent).Any(static outer => outer is IConditionalAccessOperation)));

    private static (BinaryOperatorKind Kind, IOperation Left, IOperation Right)? Compared(IBinaryOperation binary)
        => binary.OperatorMethod is not (null or { ContainingType.TypeKind: TypeKind.Interface }) ? null : binary.OperatorKind switch {
            BinaryOperatorKind.GreaterThan => (BinaryOperatorKind.LessThan, binary.RightOperand, binary.LeftOperand),
            BinaryOperatorKind.GreaterThanOrEqual => (BinaryOperatorKind.LessThanOrEqual, binary.RightOperand, binary.LeftOperand),
            var kind and (BinaryOperatorKind.LessThan or BinaryOperatorKind.LessThanOrEqual or BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals)
                => (kind, binary.LeftOperand, binary.RightOperand),
            _ => null,
        };

    // --- [TYPES]

    private Bindings? Unified(ISymbol? pattern, ISymbol? subject, Bindings held)
        => pattern is ITypeSymbol type ? Unified(type, subject as ITypeSymbol, held)
            : pattern is null || subject is null || !Overridden(subject).Any(member => Same(pattern, member))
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
            (null, null) => held,
            (ITypeParameterSymbol { Ordinal: var ordinal } type, { } actual) when Same(type.ContainingSymbol, Owner)
                => !held.Types.TryGetValue(ordinal, out ITypeSymbol? earlier) ? held with { Types = held.Types.Add(ordinal, actual) }
                    : SymbolEqualityComparer.Default.Equals(earlier, actual) ? held
                    : null,
            (INamedTypeSymbol { IsGenericType: true } left, INamedTypeSymbol right) => Same(left, right) ? Unified(left.TypeArguments, right.TypeArguments, held) : null,
            (IArrayTypeSymbol left, IArrayTypeSymbol right) => left.Rank == right.Rank ? Unified(left.ElementType, right.ElementType, held) : null,
            _ => SymbolEqualityComparer.Default.Equals(pattern, subject) ? held : null,
        };

    // --- [RENDERING]

    private ImmutableArray<(string Literal, SyntaxNode? Operand)> Pieces(Bindings match, CancellationToken token) {
        SourceText text = Wanted.SyntaxTree.GetText(token);
        ImmutableArray<(SyntaxNode Use, Operand Held)> uses = [
            .. Placed.SelectMany(row => row.Select(use => (Use: use, Held: match.Operands[row.Key]))).OrderBy(static row => row.Use.SpanStart),
        ];
        return [
            .. uses.Select((row, index) => (
                text.ToString(TextSpan.FromBounds(index is 0 ? Wanted.Body.SpanStart : Resumed(uses[index - 1]), row.Use.SpanStart)) + Opened(row),
                Implied(row.Held) ? null : row.Held.Value.Syntax)),
            (text.ToString(TextSpan.FromBounds(uses.IsEmpty ? Wanted.Body.SpanStart : Resumed(uses[^1]), Wanted.Body.Span.End)), null),
        ];
    }

    private static int Resumed((SyntaxNode Use, Operand Held) row) => Implied(row.Held) && Accessed(row.Use) is { } access ? access.Name.SpanStart : row.Use.Span.End;

    private static string Opened((SyntaxNode Use, Operand Held) row)
        => row.Held.Over switch {
            [] => Implied(row.Held) && Accessed(row.Use) is null ? "this" : "",
            [var only] => $"{Anchored(only)}{only.Name} => ",
            [var first, ..] over => $"{Anchored(first)}({string.Join(", ", over.Select(static variable => variable.Name))}) => ",
        };

    private static string Anchored(ISymbol variable) => variable.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.AnonymousFunction, IsStatic: true } ? "static " : "";

    private static bool Implied(Operand operand) => operand.Value is IInstanceReferenceOperation { IsImplicit: true };

    private static MemberAccessExpressionSyntax? Accessed(SyntaxNode use) => use.Parent is MemberAccessExpressionSyntax access && access.Expression == use ? access : null;

    private static Rewrite Rendered(ImmutableArray<(string Literal, SyntaxNode? Operand)> pieces) {
        Rewrite text = new(pieces.Sum(static piece => piece.Literal.Length), pieces.Length);
        foreach ((string literal, SyntaxNode? operand) in pieces) {
            text.AppendLiteral(literal);
            if (operand is not null) text.AppendFormatted(operand);
        }

        return text;
    }

    private static string Shown(string code) => string.Join(" ", code.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public abstract class TemplateSource(params DiagnosticDescriptor[] rules) : RuleSource(rules) {
    internal sealed override bool Reported(Host host, CancellationToken token) => true;

    internal sealed override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        ILookup<bool, Template> templates = TemplateRows.Bound(host, token)
            .ToLookup(static template => template.Root is not (IBinaryOperation or IUnaryOperation) && Target(template.Root) is not null);
        ILookup<(OperationKind, BinaryOperatorKind, SpecialType, int), Template> shapes = templates[false].ToLookup(static template => Key(template.Root));
        bool folds = templates[false].All(static template => Folds(template.Root) && Combination.Of(template.Root) is null or { Terms.Length: 1 });
        return [
            .. templates[true].GroupBy(static template => Declaration(Target(template.Root)!), SymbolEqualityComparer.Default)
                .Select(rows => new Rule.Call([rows.Key], (operation, analysis) => Report(rows, host, operation, analysis))),
            new Rule.Operation([.. templates[false].SelectMany(static template => Kinds(template.Root)).Distinct()], (operation, analysis) => {
                if ((!folds || Folds(operation)) && !Nested(operation)) Report(shapes[Key(operation)], host, operation, analysis);
            }),
        ];
    }

    private static IEnumerable<OperationKind> Kinds(IOperation root)
        => Combination.FamilyOf(root) is BinaryOperatorKind.Add ? [OperationKind.Binary, OperationKind.Unary] : [root.Kind];

    private static bool Folds(IOperation operation)
        => operation switch {
            IBinaryOperation { LeftOperand.ConstantValue.HasValue: true } or IBinaryOperation { RightOperand.ConstantValue.HasValue: true } => true,
            IBinaryOperation => false,
            IUnaryOperation { Operand: var inner } => Folds(Stripped(inner)),
            _ => true,
        };

    private static bool Nested(IOperation operation)
        => Combination.FamilyOf(operation) is { } family && operation.Parent is { ConstantValue.HasValue: false } parent && Combination.FamilyOf(parent) == family;

    private static (OperationKind Kind, BinaryOperatorKind Family, SpecialType Type, int Width) Key(IOperation operation)
        => Combination.Of(operation) is { } terms
            ? (OperationKind.Binary, terms.Family, operation.Type?.SpecialType ?? SpecialType.None, terms.Terms.Length)
            : (operation.Kind, BinaryOperatorKind.None, SpecialType.None, operation.ChildOperations.Count);

    private static void Report(IEnumerable<Template> templates, Host host, IOperation operation, OperationAnalysisContext analysis) {
        if (operation is { ConstantValue.HasValue: false, IsImplicit: false }
            && templates.Select(template => template.Find(operation, host, analysis.CancellationToken)).OfType<Diagnostic>().FirstOrDefault() is { } found)
            analysis.ReportDiagnostic(found);
    }
}
