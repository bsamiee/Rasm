using System.Collections.Immutable;
using System.Globalization;
using System.Runtime.CompilerServices;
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
    internal static readonly Bindings s_empty = new(ImmutableDictionary<int, Operand>.Empty, ImmutableDictionary<int, ITypeSymbol>.Empty, ImmutableDictionary.Create<ISymbol, ISymbol>(SymbolEqualityComparer.Default));
}

internal sealed record Template(DiagnosticDescriptor Rule, IMethodSymbol Owner, IAnonymousFunctionOperation Written, LambdaExpressionSyntax Call, SemanticModel Model) {

    // --- [ROOTS]

    private ILookup<int, SyntaxNode> Reads { get; } = Uses(Written.Syntax, Model);

    private ILookup<int, SyntaxNode> Called { get; } = Uses(Call, Model);

    private ImmutableArray<IOperation> Steps { get; } = [.. Written.Body.Operations.Where(static step => step is not IReturnOperation { ReturnedValue: null })];

    private bool Expression => Written.Syntax is LambdaExpressionSyntax { ExpressionBody: not null };

    private int Anchor => Steps.Select(static (step, index) => (step, index)).First(static row => row.step is not IVariableDeclarationGroupOperation).index;

    internal IOperation Root => Expression ? Sole(Written.Body)! : Steps[Anchor] is IExpressionStatementOperation { Operation: var called } ? Stripped(called) : Steps[Anchor];

    internal bool Complete
        => !Written.Descendants().Any(static held => held.Kind is OperationKind.Invalid || held.Type is IErrorTypeSymbol)
        && Model.GetOperation(Call, CancellationToken.None) is { } call && !call.Descendants().Any(static held => held.Kind is OperationKind.Invalid || held.Type is IErrorTypeSymbol);

    // --- [FINDINGS]

    internal Diagnostic? Find(IOperation subject, CancellationToken token)
        => (Expression ? Whole(subject) : Run(subject, token)) is { } found && !Quoted(subject) && Binds(found.Held, subject)
            ? Edit.Report(Rule, found.Span, FormattableStringFactory.Create(
                string.Concat(Enumerable.Range(0, found.Parts.Length).Select(static index => $"{{{index.ToString(CultureInfo.InvariantCulture)}}}")), [.. found.Parts]),
                Shown(subject.Syntax), Shown(Call.ExpressionBody!.ReplaceNodes(Called.SelectMany(static uses => uses), (use, _) => SyntaxFactory.ParseExpression(string.Concat(Parts(use, found.Held))))))
            : null;

    private (Bindings Held, Location Span, ImmutableArray<object> Parts)? Whole(IOperation subject)
        => Matches(Root, subject, Bindings.s_empty).FirstOrDefault(Sound) is { } match ? (match, subject.Syntax.GetLocation(), Rendered(match)) : null;

    private (Bindings Held, Location Span, ImmutableArray<object> Parts)? Run(IOperation subject, CancellationToken token) {
        ILocalSymbol? returned = Steps is [.., IReturnOperation { ReturnedValue: { } value }] ? (Stripped(value) as ILocalReferenceOperation)?.Local : null;
        ImmutableArray<IOperation> pattern = returned is null ? Steps : Steps.RemoveAt(Steps.Length - 1);
        IOperation statement = subject.Parent is IExpressionStatementOperation expression ? expression : subject;
        return statement.Parent is IBlockOperation { Operations: var siblings } block && siblings.IndexOf(statement) - Anchor is >= 0 and var start && start + pattern.Length <= siblings.Length
            && siblings.AsSpan().Slice(start, pattern.Length).ToArray() is var window
            && Sequence(pattern, [.. window], Bindings.s_empty).FirstOrDefault(Sound) is { } match
            && (returned is null ? null : match.Locals[returned]) is var kept
            && !siblings.Except(window).SelectMany(static outside => outside.DescendantsAndSelf()).Any(outside => Variable(outside) is { } read && !Same(read, kept) && match.Locals.Values.Contains(read, SymbolEqualityComparer.Default))
            ? siblings.Skip(start + pattern.Length).FirstOrDefault() is IReturnOperation { ReturnedValue: ILocalReferenceOperation { Local: var result } } closing && Same(result, kept)
                ? (match, Spanned(window[0], closing), ["return ", .. Rendered(match), ";"])
                : (match, Spanned(window[0], window[^1]), kept is ILocalSymbol local
                    ? [((VariableDeclarationSyntax)local.DeclaringSyntaxReferences[0].GetSyntax(token).Parent!).Type, $" {local.Name} = ", .. Rendered(match), ";"]
                    : [.. Rendered(match), ";"])
            : null;
        static Location Spanned(IOperation first, IOperation last) => Location.Create(first.Syntax.SyntaxTree, TextSpan.FromBounds(first.Syntax.SpanStart, last.Syntax.Span.End));
    }

    private bool Sound(Bindings match) {
        ImmutableArray<int> effects = [.. match.Operands.Where(static row => !Pure(row.Value.Value)).Select(static row => row.Key)];
        return effects.All(ordinal => Reads[ordinal].Count() is 1 && Called[ordinal].Count() is 1
                && !Reads[ordinal].Concat(Called[ordinal]).Any(static use => use.Ancestors().TakeWhile(static held => held is not LambdaExpressionSyntax { Parent: ArgumentSyntax { Parent.Parent: BaseObjectCreationExpressionSyntax } })
                    .Any(static held => held is LambdaExpressionSyntax or ForStatementSyntax or WhileStatementSyntax or DoStatementSyntax)))
            && effects.OrderBy(ordinal => Reads[ordinal].First().SpanStart).SequenceEqual(effects.OrderBy(ordinal => Called[ordinal].First().SpanStart));
    }

    private static ILookup<int, SyntaxNode> Uses(SyntaxNode lambda, SemanticModel model)
        => lambda.DescendantNodes().OfType<IdentifierNameSyntax>().Select(name => (Name: name, Symbol: model.GetSymbolInfo(name, CancellationToken.None).Symbol as IParameterSymbol))
            .Where(row => row.Symbol is { } parameter && parameter.DeclaringSyntaxReferences.Any(reference => lambda == reference.GetSyntax(CancellationToken.None).FirstAncestorOrSelf<LambdaExpressionSyntax>()))
            .ToLookup(static row => row.Symbol!.Ordinal, static row => (SyntaxNode)row.Name);

    internal static bool Pure(IOperation operation)
        => operation.DescendantsAndSelf().All(static held => held is ILiteralOperation or ILocalReferenceOperation or IParameterReferenceOperation or IFieldReferenceOperation or IPropertyReferenceOperation or IInstanceReferenceOperation
            or IArrayElementReferenceOperation or IArgumentOperation or IConversionOperation or IBinaryOperation or IUnaryOperation or IDefaultValueOperation or ITypeOfOperation or ISizeOfOperation or INameOfOperation
            or ITupleOperation or IConditionalOperation or ICoalesceOperation or IAnonymousFunctionOperation or IDelegateCreationOperation or IMethodReferenceOperation)
        || operation is IDelegateCreationOperation or IAnonymousFunctionOperation;

    // --- [MATCHING]

    internal IEnumerable<Bindings> Matches(IOperation pattern, IOperation subject, Bindings held)
        => (Stripped(pattern), Stripped(subject)) switch {
            (IParameterReferenceOperation { Parameter: var parameter }, _) when Same(parameter.ContainingSymbol, Written.Symbol) => Bound(parameter, parameter.Type, subject, [], held),
            (IInvocationOperation { TargetMethod: { MethodKind: MethodKind.DelegateInvoke, ReturnType: var type }, Instance: IParameterReferenceOperation { Parameter: var function }, Arguments: var over }, _)
                when Same(function.ContainingSymbol, Written.Symbol) =>
                Bound(function, type, subject, [.. over.Select(static argument => Variable(Stripped(argument.Value))).OfType<ISymbol>().Select(variable => held.Locals.TryGetValue(variable, out ISymbol? mapped) ? mapped : variable)], held),
            _ when pattern.ConstantValue is { HasValue: true, Value: var expected } => subject.ConstantValue is { HasValue: true, Value: var actual } && Equals(expected, actual) ? [held] : [],
            (var left, var right) when Combination.Of(left) is { } terms =>
                Combination.Of(right) is { } found && found.Covers(terms, right.Type?.SpecialType) && Unified(left.Type, right.Type, held) is { } typed
                    ? Assigned(terms.Terms, found.Terms, found.Commutes, typed) : [],
            (IBinaryOperation left, IBinaryOperation right) when Compared(left) is { } expected => Compared(right) is { } actual && expected.Kind == actual.Kind
                ? Pairs([expected.Left, expected.Right], [actual.Left, actual.Right], held)
                    .Concat(expected.Kind is BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals ? Pairs([expected.Left, expected.Right], [actual.Right, actual.Left], held) : [])
                : [],
            (ILocalReferenceOperation or IParameterReferenceOperation, ILocalReferenceOperation or IParameterReferenceOperation) =>
                Variable(Stripped(pattern)) is { } left && Same(held.Locals.TryGetValue(left, out ISymbol? mapped) ? mapped : left, Variable(Stripped(subject))) ? [held] : [],
            (IInvocationOperation left, IInvocationOperation right) => (left.Instance is null) == (right.Instance is null) && Unified(left.TargetMethod, right.TargetMethod, held) is { } typed
                ? Pairs([.. Optional(left.Instance), .. Ordered(left.Arguments)], [.. Optional(right.Instance), .. Ordered(right.Arguments)], typed) : [],
            (IObjectCreationOperation left, IObjectCreationOperation right) => (left.Initializer is null) == (right.Initializer is null) && Unified(left.Constructor, right.Constructor, held) is { } typed
                ? Pairs([.. Ordered(left.Arguments), .. Optional(left.Initializer)], [.. Ordered(right.Arguments), .. Optional(right.Initializer)], typed) : [],
            (IMemberReferenceOperation left, IMemberReferenceOperation right) => left.Kind == right.Kind && (left.Instance is null) == (right.Instance is null) && Unified(left.Member, right.Member, held) is { } typed
                ? Pairs([.. Optional(left.Instance), .. Ordered((left as IPropertyReferenceOperation)?.Arguments ?? [])], [.. Optional(right.Instance), .. Ordered((right as IPropertyReferenceOperation)?.Arguments ?? [])], typed) : [],
            (IAnonymousFunctionOperation left, IAnonymousFunctionOperation right) => left.Symbol.Parameters.Length == right.Symbol.Parameters.Length
                ? (Sole(left.Body), held with { Locals = held.Locals.SetItems(left.Symbol.Parameters.Zip(right.Symbol.Parameters, static (from, to) => new KeyValuePair<ISymbol, ISymbol>(from, to))) }) switch {
                    (IInvocationOperation { TargetMethod.MethodKind: MethodKind.DelegateInvoke } whole, var scoped) when Sole(right.Body) is null => Matches(whole, right.Body, scoped),
                    (_, var scoped) => Sequence(Body(left.Body), Body(right.Body), scoped),
                } : [],
            (IVariableDeclaratorOperation left, IVariableDeclaratorOperation right) => Unified(left.Symbol.Type, right.Symbol.Type, held) is { } typed
                ? Pairs([.. left.ChildOperations], [.. right.ChildOperations], typed with { Locals = typed.Locals.SetItem(left.Symbol, right.Symbol) }) : [],
            (IBlockOperation left, _) => Sequence(Body(left), Stripped(subject) is IBlockOperation right ? Body(right) : [subject], held),
            (var left, IBlockOperation { Operations: [var only] }) when left is not IBlockOperation => Matches(left, only, held),
            (IReturnOperation { ReturnedValue: { } left }, IReturnOperation { ReturnedValue: { } right }) => Matches(left, right, held),
            (var left, var right) => Shape.Of(left, static _ => null, excluded: null) is { Kind: not OperationKind.None } expected && Shape.Of(right, static _ => null, excluded: null) is var actual
                && expected.Kind == actual.Kind && Equals(expected.Detail, actual.Detail) && (expected.Member is null) == (actual.Member is null)
                && Unified(left.Type, right.Type, held) is { } typed && (expected.Member is null ? typed : Unified(expected.Member, actual.Member, typed)) is { } member
                ? Pairs([.. left.ChildOperations], [.. right.ChildOperations], member) : [],
        };

    private static ImmutableArray<IOperation> Optional(IOperation? operation) => operation is null ? [] : [operation];

    private static IEnumerable<IOperation> Ordered(ImmutableArray<IArgumentOperation> arguments) => arguments.OrderBy(static argument => argument.Parameter?.Ordinal).Select(static argument => argument.Value);

    private static ImmutableArray<IOperation> Body(IBlockOperation block) => [.. block.Operations.Where(static step => step is not IReturnOperation { ReturnedValue: null, IsImplicit: true })];

    private IEnumerable<Bindings> Pairs(ImmutableArray<IOperation> pattern, ImmutableArray<IOperation> subject, Bindings held) => pattern.Length == subject.Length ? Sequence(pattern, subject, held) : [];

    private IEnumerable<Bindings> Sequence(ImmutableArray<IOperation> pattern, ImmutableArray<IOperation> subject, Bindings held)
        => pattern.Length != subject.Length ? [] : pattern.IsEmpty ? [held] : Matches(pattern[0], subject[0], held).SelectMany(found => Sequence(pattern.RemoveAt(0), subject.RemoveAt(0), found));

    private IEnumerable<Bindings> Assigned(ImmutableArray<(IOperation Term, bool Inverse)> pattern, ImmutableArray<(IOperation Term, bool Inverse)> subject, bool commutes, Bindings held)
        => pattern.IsEmpty ? [held] : Enumerable.Range(0, commutes ? subject.Length : 1).Where(index => subject[index].Inverse == pattern[0].Inverse)
            .SelectMany(index => Matches(pattern[0].Term, subject[index].Term, held).SelectMany(found => Assigned(pattern.RemoveAt(0), subject.RemoveAt(index), commutes, found)));

    private IEnumerable<Bindings> Bound(IParameterSymbol parameter, ITypeSymbol type, IOperation subject, ImmutableArray<ISymbol> over, Bindings held)
        => (from step in Chain(subject, static held => held is IConversionOperation { IsImplicit: true, OperatorMethod: null } conversion ? conversion.Operand : null)
            from candidate in step is IInstanceReferenceOperation ? Bases(step.Type) : Enumerable.Repeat(step.Type, 1)
            let unified = type.SpecialType is SpecialType.System_Void ? held
                : Unified(type, candidate, held) ?? (candidate is not null && subject.SemanticModel?.Compilation.ClassifyCommonConversion(candidate, type) is { IsImplicit: true, IsReference: true } ? held : null)
            where unified is not null
            select (Value: step, Typed: unified)).FirstOrDefault() is { Typed: { } typed, Value: var value }
            && Detachable(value)
            && !value.DescendantsAndSelf().Select(Variable).OfType<ISymbol>().Any(read => held.Locals.Values.Contains(read, SymbolEqualityComparer.Default) && !over.Contains(read, SymbolEqualityComparer.Default))
            ? held.Operands.TryGetValue(parameter.Ordinal, out Operand? earlier)
                ? earlier.Over.SequenceEqual(over, SymbolEqualityComparer.Default) && Matches(earlier.Value, value, Bindings.s_empty).Any() ? [typed] : []
                : [typed with { Operands = typed.Operands.Add(parameter.Ordinal, new(value, over)) }]
            : [];

    private static bool Detachable(IOperation value)
        => value.DescendantsAndSelf().All(held => held.Syntax is not BaseExpressionSyntax
            && (held is not IConditionalAccessInstanceOperation || Chain(held.Parent, static outer => outer.Parent).TakeWhile(outer => outer != value.Parent).Any(static outer => outer is IConditionalAccessOperation)));

    private static (BinaryOperatorKind Kind, IOperation Left, IOperation Right)? Compared(IBinaryOperation binary)
        => binary.OperatorMethod is not (null or { ContainingType.TypeKind: TypeKind.Interface }) ? null : binary.OperatorKind switch {
            BinaryOperatorKind.GreaterThan => (BinaryOperatorKind.LessThan, binary.RightOperand, binary.LeftOperand),
            BinaryOperatorKind.GreaterThanOrEqual => (BinaryOperatorKind.LessThanOrEqual, binary.RightOperand, binary.LeftOperand),
            var kind and (BinaryOperatorKind.LessThan or BinaryOperatorKind.LessThanOrEqual or BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals) => (kind, binary.LeftOperand, binary.RightOperand),
            _ => null,
        };

    // --- [TYPES]

    private Bindings? Unified(ISymbol? pattern, ISymbol? subject, Bindings held)
        => pattern is ITypeSymbol type ? Unified(type, subject as ITypeSymbol, held)
            : !Overridden(subject).Any(held => Same(pattern, held)) ? null
            : Unified(pattern!.ContainingType?.TypeArguments ?? [], subject!.ContainingType?.TypeArguments ?? [], held) is { } outer && (pattern, subject) is (IMethodSymbol left, IMethodSymbol right)
                ? Unified(left.TypeArguments, right.TypeArguments, outer)
                : Unified(pattern.ContainingType?.TypeArguments ?? [], subject.ContainingType?.TypeArguments ?? [], held);

    private Bindings? Unified(ImmutableArray<ITypeSymbol> pattern, ImmutableArray<ITypeSymbol> subject, Bindings held)
        => pattern.Length == subject.Length ? pattern.Zip(subject, static (left, right) => (left, right)).Aggregate((Bindings?)held, (found, row) => found is null ? null : Unified(row.left, row.right, found)) : null;

    private Bindings? Unified(ITypeSymbol? pattern, ITypeSymbol? subject, Bindings held)
        => (pattern, subject) switch {
            (null, null) => held,
            (ITypeParameterSymbol { Ordinal: var ordinal } type, { } actual) when Same(type.ContainingSymbol, Owner) =>
                held.Types.TryGetValue(ordinal, out ITypeSymbol? earlier) ? SymbolEqualityComparer.Default.Equals(earlier, actual) ? held : null : held with { Types = held.Types.Add(ordinal, actual) },
            (INamedTypeSymbol { IsGenericType: true } left, INamedTypeSymbol right) => Same(left, right) ? Unified(left.TypeArguments, right.TypeArguments, held) : null,
            (IArrayTypeSymbol left, IArrayTypeSymbol right) => left.Rank == right.Rank ? Unified(left.ElementType, right.ElementType, held) : null,
            _ => SymbolEqualityComparer.Default.Equals(pattern, subject) ? held : null,
        };

    private ITypeSymbol Filled(ITypeSymbol type, Bindings match)
        => type switch {
            ITypeParameterSymbol { Ordinal: var ordinal } held when Same(held.ContainingSymbol, Owner) && match.Types.TryGetValue(ordinal, out ITypeSymbol? actual) => actual,
            INamedTypeSymbol { IsGenericType: true, IsUnboundGenericType: false } named => named.OriginalDefinition.Construct([.. named.TypeArguments.Select(argument => Filled(argument, match))]),
            IArrayTypeSymbol array => Model.Compilation.CreateArrayTypeSymbol(Filled(array.ElementType, match), array.Rank),
            _ => type,
        };

    // --- [RENDERING]

    private ImmutableArray<object> Rendered(Bindings match) => [.. Parts(Call.ExpressionBody, match)];

    private IEnumerable<object> Parts(SyntaxNodeOrToken piece, Bindings match)
        => (piece.AsNode(), piece.AsNode() is ExpressionSyntax expression ? Model.GetSymbolInfo(expression, CancellationToken.None).Symbol : null) switch {
            (null, _) => [piece.AsToken().Text + string.Concat(piece.GetTrailingTrivia().Where(static trivia => trivia.IsKind(SyntaxKind.WhitespaceTrivia)))],
            (IdentifierNameSyntax, IParameterSymbol parameter) when parameter.ContainingSymbol is IMethodSymbol owner && Same(owner, Model.GetSymbolInfo(Call, CancellationToken.None).Symbol) && match.Operands.TryGetValue(parameter.Ordinal, out Operand? operand) =>
                [
                    operand.Over.Any(static variable => variable is IParameterSymbol { ContainingSymbol: { IsStatic: true } }) ? "static " : "",
                    operand.Over switch {
                        [] => "",
                        [var only] => $"{only.Name} => ",
                        var over => $"({string.Join(", ", over.Select(static variable => variable.Name))}) => ",
                    },
                    operand.Value is IInstanceReferenceOperation { IsImplicit: true } ? "this" : operand.Value.Syntax,
                ],
            (TypeSyntax and not PredefinedTypeSyntax, ITypeSymbol type) => [Filled(type, match), string.Concat(piece.GetTrailingTrivia().Where(static trivia => trivia.IsKind(SyntaxKind.WhitespaceTrivia)))],
            (InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax access, ArgumentList.Arguments: var arguments }, IMethodSymbol { MethodKind: MethodKind.ReducedExtension, ReducedFrom: { } method }) => [
                method.ContainingType, ".", .. Parts(access.Name, match), "(", .. Parts(access.Expression, match), .. arguments.SelectMany(argument => Parts(argument, match).Prepend(", ")), ")",
            ],
            (var node, _) => node.ChildNodesAndTokens().SelectMany(child => Parts(child, match)),
        };

    private static string Shown(SyntaxNode code) => string.Join(" ", code.ToString().Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));

    private bool Binds(Bindings match, IOperation subject)
        => subject.SemanticModel is { } model && SyntaxFactory.ParseExpression(string.Concat(Rendered(match).Select(static part => part switch {
            ExpressionSyntax node => SyntaxFactory.ParenthesizedExpression(node),
            ITypeSymbol type => type.ToDisplayString(SymbolDisplayFormat.FullyQualifiedFormat),
            _ => part,
        }))) is var call
            && model.GetSpeculativeSymbolInfo(subject.Syntax.SpanStart, call, SpeculativeBindingOption.BindAsExpression) is { Symbol: not null }
            && (!Expression || subject.Parent is IExpressionStatementOperation
                || (model.GetSpeculativeTypeInfo(subject.Syntax.SpanStart, call, SpeculativeBindingOption.BindAsExpression).Type is { } found && subject.Type is { } wanted
                    && model.Compilation.ClassifyCommonConversion(found, wanted) is { IsImplicit: true } conversion && (conversion.IsIdentity || conversion.IsReference)));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal static class Templates {
    private static readonly ConditionalWeakTable<IAssemblySymbol, Tuple<ImmutableArray<IAssemblySymbol>, ImmutableArray<Template>>> s_bound = new();

    internal static ImmutableArray<Template> For(Compilation compilation) {
        ImmutableArray<IAssemblySymbol> references = compilation.SourceModule.ReferencedAssemblySymbols;
        IAssemblySymbol core = compilation.GetSpecialType(SpecialType.System_Object).ContainingAssembly;
        if (s_bound.TryGetValue(core, out Tuple<ImmutableArray<IAssemblySymbol>, ImmutableArray<Template>>? held) && held.Item1.AsEnumerable().SequenceEqual(references, SymbolEqualityComparer.Default)) return held.Item2;

        ImmutableArray<Template> bound = [.. Bound(compilation.RemoveAllSyntaxTrees().AddSyntaxTrees(TemplateRows.s_trees))];
        _ = s_bound.Remove(core);
        _ = s_bound.GetValue(core, _ => Tuple.Create(references, bound));
        return bound;
    }

    private static IEnumerable<Template> Bound(Compilation compilation)
        => from rows in TemplateRows.s_rows.GroupBy(static row => row.Method.SyntaxTree)
           let model = compilation.GetSemanticModel(rows.Key)
           where rows.Key.GetCompilationUnitRoot(CancellationToken.None).Usings.All(held => held.Name is null || model.GetSymbolInfo(held.Name, CancellationToken.None).Symbol is not null)
           from row in rows
           let owner = model.GetDeclaredSymbol(row.Method, CancellationToken.None)
           from element in ((CollectionExpressionSyntax)row.Method.ExpressionBody!.Expression).Elements.OfType<ExpressionElementSyntax>()
           let lambdas = ((BaseObjectCreationExpressionSyntax)element.Expression).ArgumentList!.Arguments.Select(static argument => argument.Expression).OfType<LambdaExpressionSyntax>().ToImmutableArray()
           from written in lambdas.Skip(1)
           let template = model.GetOperation(written, CancellationToken.None) is IAnonymousFunctionOperation function ? new Template(row.Rule, owner, function, lambdas[0], model) : null
           where template?.Complete is true
           select template;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public abstract class TemplateSource() : RuleSource([.. TemplateRows.s_rows.Select(static row => row.Rule)]) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        ILookup<bool, Template> templates = Templates.For(compilation).ToLookup(static template => Target(template.Root) is not null);
        ILookup<(OperationKind, BinaryOperatorKind, SpecialType, int), Template> operators = templates[false].ToLookup(static template => Key(template.Root, template.Root.Type?.SpecialType ?? SpecialType.None));
        return [
            .. templates[true].GroupBy(static template => Declaration(Target(template.Root)!), SymbolEqualityComparer.Default)
                .Select(static rows => (Member: rows.Key!, Rows: rows.ToImmutableArray()))
                .Select(static group => new Rule.Members<IOperation>([group.Member], (operation, analysis) => Found(group.Rows, operation, analysis.CancellationToken))),
            .. operators.Count is 0 ? (ImmutableArray<Rule>)[] : [new Rule.Operations<IOperation>(
                [.. operators.Select(static rows => rows.Key.Item1).Append(OperationKind.Unary).Distinct()],
                (operation, analysis) => Combination.FamilyOf(operation) is { } family && operation.Parent is { } parent && Combination.FamilyOf(parent) == family && parent.ConstantValue is not { HasValue: true }
                    ? []
                    : Found(operators[Key(operation, operation.Type?.SpecialType ?? SpecialType.None)], operation, analysis.CancellationToken))],
        ];
    }

    private static (OperationKind Kind, BinaryOperatorKind Family, SpecialType Type, int Width) Key(IOperation operation, SpecialType type)
        => Combination.Of(operation) is { } terms ? (OperationKind.Binary, terms.Family, type, terms.Terms.Length) : (operation.Kind, BinaryOperatorKind.None, SpecialType.None, operation.ChildOperations.Count);

    private static IEnumerable<Diagnostic> Found(IEnumerable<Template> templates, IOperation operation, CancellationToken token)
        => operation.ConstantValue is { HasValue: true } ? [] : templates.Select(template => template.Find(operation, token)).OfType<Diagnostic>().Take(1);
}
