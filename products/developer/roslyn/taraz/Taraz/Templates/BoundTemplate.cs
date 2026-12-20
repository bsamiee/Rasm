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
        => compilation is null || Types.IsEmpty ? type
            : MetadataNames.Substitute(compilation, type, parameter => IsSame(parameter.ContainingSymbol, owner) ? Types.GetValueOrDefault(parameter.Ordinal) : null);
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class BoundTemplate(DiagnosticDescriptor rule, IAnonymousFunctionOperation patternLambda, TemplateReplacement replacement) {
    private readonly (ImmutableArray<IOperation> Pattern, ILocalSymbol? Returned, int Anchor, bool Returns) _statement
        = patternLambda.Syntax is LambdaExpressionSyntax { ExpressionBody: not null } ? default : ParseStatement(patternLambda.Body);

    private readonly (bool Complete, ImmutableDictionary<int, int> Eager) _evaluation = replacement.Evaluation(patternLambda);

    // --- [ROOTS]

    internal IOperation Root
        => field ??= _statement.Pattern.IsDefault ? SingleOperation(patternLambda.Body)!
            : _statement.Pattern[_statement.Anchor] switch {
                IExpressionStatementOperation { Operation: var expression } => SkipConversions(expression),
                IVariableDeclarationGroupOperation { Declarations: [{ Declarators: [{ Initializer.Value: { } value }] }] } => SkipConversions(value),
                var statement => statement,
            };

    internal bool IsComplete => (_statement.Pattern.IsDefault ? SingleOperation(patternLambda.Body) is not null : _statement.Anchor >= 0) && _evaluation.Complete;

    private static (ImmutableArray<IOperation> Pattern, ILocalSymbol? Returned, int Anchor, bool Returns) ParseStatement(IBlockOperation body) {
        ImmutableArray<IOperation> statements = BodyOf(body);
        ILocalSymbol? returned = statements is [.., IReturnOperation { ReturnedValue: { } value }] ? (SkipConversions(value) as ILocalReferenceOperation)?.Local : null;
        ImmutableArray<IOperation> pattern = returned is null ? statements : statements.RemoveAt(statements.Length - 1);
        int firstNonDeclaration = pattern.TakeWhile(static statement => statement is IVariableDeclarationGroupOperation).Count();
        return (pattern, returned, Math.Min(firstNonDeclaration, pattern.Length - 1), returned is null && statements is [.., IReturnOperation]);
    }

    // --- [FINDINGS]

    internal bool Covers(IOperation subject, DiagnosticDescriptor descriptor)
        => rule.Equals(descriptor) && _statement.Pattern.IsDefault && Matches(Root, subject, Bindings.s_empty).Any(KeepsEvaluation);

    internal Diagnostic? Find(IOperation subject, CompilationStart host, CancellationToken token)
        => subject.SemanticModel is { } model && !IsCapturedAsSyntax(subject, host)
            && (_statement.Pattern.IsDefault ? FindExpression(subject, model) : FindStatements(subject, model, token)) is { } match
            ? rule.With(
                Location.Create(subject.Syntax.SyntaxTree, TextSpan.FromBounds(match.Sites[0].SpanStart, match.Sites[^1].Span.End)), model,
                [match.Rendered.Edit, .. match.Sites.Skip(1).Select(site => Edits.Remove(site, token))], token,
                SingleLine(string.Join(" ", match.Sites.Select(static site => site.ToString()))),
                SingleLine(match.Rendered.Display))
            : null;

    private (ImmutableArray<SyntaxNode> Sites, (Edit.Replacement Edit, string Display) Rendered)? FindExpression(IOperation subject, SemanticModel model)
        => Matches(Root, subject, Bindings.s_empty).FirstOrDefault(KeepsEvaluation) is { } match ? ([subject.Syntax], replacement.Render(subject.Syntax, model, match)) : null;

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
        if (start < 0 || end > siblings.Length) return null;

        ImmutableArray<IOperation> window = siblings.Slice(start, _statement.Pattern.Length);
        if (MatchAll(_statement.Pattern, window, Bindings.s_empty).FirstOrDefault(KeepsEvaluation) is not { } match) return null;

        ISymbol? result = _statement.Returned is null ? null : match.SubjectLocal(_statement.Returned);
        if (_statement.Returned is not null && IsSame(result, _statement.Returned)) return null;

        IReturnOperation? exit = end < siblings.Length && siblings[end] is IReturnOperation { ReturnedValue: { } returnedValue } returning
            && SkipConversions(returnedValue) is ILocalReferenceOperation { Local: var local } && IsSame(local, result) ? returning : null;
        ImmutableHashSet<ISymbol> outside = [with(SymbolEqualityComparer.Default), .. siblings.Where((sibling, index) => (index < start || index >= end) && sibling != exit)
            .SelectMany(static sibling => sibling.DescendantsAndSelf()).Select(Variable).OfType<ISymbol>()];
        if (match.Locals.Values.Any(symbol => !IsSame(symbol, result) && outside.Contains(symbol))) return null;
        ImmutableArray<SyntaxNode> sites = [.. window.Select(static matched => matched.Syntax)];
        (string prefix, SyntaxNode? declaredType, ImmutableArray<SyntaxNode> replaced) = (exit, result) switch {
            ( { } returned, { } symbol) when !outside.Contains(symbol) => ("return ", null, sites.Add(returned.Syntax)),
            (_, ILocalSymbol { DeclaringSyntaxReferences: [var reference, ..] } symbol) when reference.GetSyntax(token).Parent is VariableDeclarationSyntax { Type: var type }
                => ($" {Rewrite.Identifier(symbol)} = ", type, sites),
            _ => (_statement.Returns ? "return " : "", null, sites),
        };
        return (replaced, replacement.Render(sites[0], model, match, prefix, declaredType, suffix: ";"));
    }

    private bool KeepsEvaluation(Bindings match) {
        if (!replacement.HasOperands(match)) return false;

        ImmutableArray<int> evaluated = [.. match.Operands.Where(static pair => pair.Value.Parameters.IsEmpty).Select(static pair => pair.Key)];
        return evaluated.All(ordinal => IsSideEffectFree(match.Operands[ordinal].Value))
            || (evaluated.All(_evaluation.Eager.ContainsKey)
                && evaluated.OrderBy(ordinal => match.Operands[ordinal].Value.Syntax.SpanStart)
                    .SequenceEqual(evaluated.OrderBy(ordinal => _evaluation.Eager[ordinal])));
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
            ((IInvocationOperation or IObjectCreationOperation or IMemberReferenceOperation) and var left, var right)
                => left.Kind == right.Kind && (CallGraph.Instance(left) is null) == (CallGraph.Instance(right) is null)
                    && (left is IObjectCreationOperation { Initializer: not null }) == (right is IObjectCreationOperation { Initializer: not null })
                    && Unify(TargetSymbol(left), TargetSymbol(right), bindings) is { } typed
                    ? MatchAll(CallGraph.Inputs(left), CallGraph.Inputs(right), typed) : [],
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
        => (SkipConversions(subject) is IInvocationOperation { TargetMethod.MethodKind: MethodKind.DelegateInvoke, Instance: { } target } call && IsSideEffectFree(target)
            && CallGraph.Inputs(call).Skip(1).Select(static argument => Variable(SkipConversions(argument))).SequenceEqual(parameters, SymbolEqualityComparer.Default)
                ? BindParameter(function, function.Type, target, [], bindings)
                : [])
            .Concat(BindParameter(function, type, subject, parameters, bindings));

    private static Bindings MapParameters(IMethodSymbol pattern, IMethodSymbol subject, Bindings bindings)
        => bindings with { Locals = bindings.Locals.SetItems(pattern.Parameters.Zip(subject.Parameters, static (left, right) => new KeyValuePair<ISymbol, ISymbol>(left, right))) };

    private static ImmutableArray<IOperation> BodyOf(IBlockOperation block) => [.. block.Operations.Where(static step => step is not IReturnOperation { ReturnedValue: null, IsImplicit: true })];

    private IEnumerable<Bindings> MatchAll(ImmutableArray<IOperation> pattern, ImmutableArray<IOperation> subject, Bindings bindings)
        => pattern.Length == subject.Length
            ? Enumerable.Range(0, pattern.Length).Aggregate(Enumerable.Repeat(bindings, 1), (matches, index) => matches.SelectMany(match => Matches(pattern[index], subject[index], match)))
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
                    ?? (IsImplicitlyConvertible(subject.SemanticModel, candidate, bindings.Substitute(type, replacement.Owner, subject.SemanticModel?.Compilation)) ? bindings : null)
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
            : pattern is null || subject is null ? null
            : (from declaration in OverriddenOrImplementedMembers(subject)
               where IsSame(pattern, declaration)
               let owner = Unify(pattern.ContainingType, declaration.ContainingType, bindings)
               where owner is not null
               select (pattern, declaration) is (IMethodSymbol left, IMethodSymbol right) ? Unify(left.TypeArguments, right.TypeArguments, owner) : owner)
                .FirstOrDefault(static match => match is not null);

    private Bindings? Unify(ImmutableArray<ITypeSymbol> pattern, ImmutableArray<ITypeSymbol> subject, Bindings bindings)
        => pattern.Length == subject.Length
            ? pattern.Zip(subject, static (left, right) => (left, right))
                .Aggregate((Bindings?)bindings, (match, pair) => match is null ? null : Unify(pair.left, pair.right, match))
            : null;

    private Bindings? Unify(ITypeSymbol? pattern, ITypeSymbol? subject, Bindings bindings)
        => (pattern, subject) switch {
            (IErrorTypeSymbol, _) or (_, IErrorTypeSymbol) => null,
            (null, null) => bindings,
            (ITypeParameterSymbol { Ordinal: var ordinal } type, { } actual) when IsSame(type.ContainingSymbol, replacement.Owner)
                => !bindings.Types.TryGetValue(ordinal, out ITypeSymbol? earlier) ? bindings with { Types = bindings.Types.Add(ordinal, actual) }
                    : SymbolEqualityComparer.Default.Equals(earlier, actual) ? bindings
                    : null,
            (INamedTypeSymbol { IsGenericType: true } left, INamedTypeSymbol right)
                => IsSame(left, right) && Unify(left.ContainingType, right.ContainingType, bindings) is { } outer ? Unify(left.TypeArguments, right.TypeArguments, outer) : null,
            (IArrayTypeSymbol left, IArrayTypeSymbol right) when left.Rank == right.Rank && left.IsSZArray == right.IsSZArray => Unify(left.ElementType, right.ElementType, bindings),
            (IPointerTypeSymbol left, IPointerTypeSymbol right) => Unify(left.PointedAtType, right.PointedAtType, bindings),
            (IFunctionPointerTypeSymbol { Signature: var left }, IFunctionPointerTypeSymbol { Signature: var right })
                when left.RefKind == right.RefKind && left.CallingConvention == right.CallingConvention
                    && left.UnmanagedCallingConventionTypes.SequenceEqual<INamedTypeSymbol>(right.UnmanagedCallingConventionTypes, SymbolEqualityComparer.Default)
                    && left.Parameters.Select(static parameter => parameter.RefKind).SequenceEqual(right.Parameters.Select(static parameter => parameter.RefKind))
                    && Unify(left.ReturnType, right.ReturnType, bindings) is { } result
                => Unify([.. left.Parameters.Select(static parameter => parameter.Type)], [.. right.Parameters.Select(static parameter => parameter.Type)], result),
            _ => SymbolEqualityComparer.Default.Equals(pattern, subject) ? bindings : null,
        };

    private static string SingleLine(string code) => string.Join(" ", code.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
}
