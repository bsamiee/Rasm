using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Globalization;
using System.Reflection;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class DuplicateBodyRule() : RuleSource(Descriptors.s_duplicateBody) {

    // --- [MATCHING]

    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        IMethodSymbol? entry = compilation.GetEntryPoint(default);
        IMethodSymbol? currentMethod = Members(WellKnownTypeProvider.GetOrCreate(compilation).Resolved(typeof(MethodBase)), nameof(MethodBase.GetCurrentMethod)).SingleOrDefault();
        return [new ScopeRule(SymbolKind.NamedType, type => {
            if (!((INamedTypeSymbol)type.Symbol).GetMembers().OfType<IMethodSymbol>().Where(Candidate).Skip(1).Any()) return;

            ConcurrentBag<Body> bodies = [];
            type.RegisterOperationBlockAction(block => {
                if (block.OwningSymbol is IMethodSymbol method && !Same(method, entry)
                    && Same(method.ContainingType, type.Symbol) && Read(method, block.OperationBlocks, currentMethod) is { } body)
                    bodies.Add(body);
            });
            type.RegisterSymbolEndAction(end => {
                foreach (Diagnostic copied in bodies.OrderBy(static body => body.Method.Locations[0].SourceTree?.FilePath, StringComparer.Ordinal).ThenBy(static body => body.Method.Locations[0].SourceSpan.Start)
                    .GroupBy(static body => (body.Method.IsStatic, body.Method.Parameters.Length, body.Steps.Length, body.Hash)).SelectMany(static bucket => Copies([.. bucket])))
                    end.ReportDiagnostic(copied);
            });
        })];
    }

    private static IEnumerable<Diagnostic> Copies(ImmutableArray<Body> ordered)
        => from copy in ordered.Select(static (item, index) => (Item: item, Index: index))
           let origin = ordered.Take(copy.Index).FirstOrDefault(copy.Item.Matches)
           where origin is not null
           select Diagnostic.Create(Descriptors.s_duplicateBody, copy.Item.Method.Locations[0], [origin.Method.Locations[0]], copy.Item.Method.Name, origin.Method.Name);

    private sealed record Body(IMethodSymbol Method, ImmutableArray<Shape> Steps, int Hash) {
        internal bool Matches(Body other)
            => !string.Equals(Method.Name, other.Method.Name, StringComparison.Ordinal)
            && Method.IsReadOnly == other.Method.IsReadOnly
            && SymbolEqualityComparer.IncludeNullability.Equals(Method.ReturnType, other.Method.ReturnType)
            && Method.ReturnNullableAnnotation == other.Method.ReturnNullableAnnotation
            && Method.Parameters.Zip(other.Method.Parameters, static (left, right) => left.NullableAnnotation == right.NullableAnnotation
                && SymbolEqualityComparer.IncludeNullability.Equals(left.Type, right.Type))
                .All(static same => same)
            && Steps.SequenceEqual(other.Steps);
    }

    // --- [BINDINGS]

    private static bool Candidate(IMethodSymbol method)
        => method is {
            MethodKind: MethodKind.Ordinary, DeclaredAccessibility: Accessibility.Private or Accessibility.Internal,
            IsAsync: false, IsVirtual: false, IsOverride: false, IsPartialDefinition: false, PartialDefinitionPart: null, Arity: 0,
            ReturnsByRef: false, ReturnsByRefReadonly: false, ExplicitInterfaceImplementations.IsEmpty: true, IsImplicitlyDeclared: false
        };

    private static Body? Read(IMethodSymbol method, ImmutableArray<IOperation> blocks, IMethodSymbol? currentMethod)
        => Candidate(method)
        && method.GetAttributes().IsEmpty && method.GetReturnTypeAttributes().IsEmpty
        && method.Parameters.All(static parameter => parameter is { RefKind: RefKind.None, ScopedKind: ScopedKind.None, IsParams: false, IsOptional: false } && parameter.GetAttributes().IsEmpty)
        && blocks is [var held] && (held is IMethodBodyOperation body ? body.BlockBody ?? body.ExpressionBody : held as IBlockOperation) is { } root
        && root.DescendantsAndSelf().ToImmutableArray() is var operations
        && operations.Where(static step => step is IBinaryOperation or IUnaryOperation or IInvocationOperation or IObjectCreationOperation or IConditionalOperation or ISwitchExpressionOperation or IAssignmentOperation or IWithOperation or IInterpolationOperation)
            .Skip(1).Any()
        && method.Parameters.Cast<ISymbol>().Concat(operations.SelectMany(static operation => operation switch {
            IAnonymousFunctionOperation function => function.Symbol.Parameters.Cast<ISymbol>(),
            IVariableDeclaratorOperation local => [local.Symbol],
            ILocalReferenceOperation { IsDeclaration: true, Local: var local } => [local],
            IDeclarationPatternOperation { DeclaredSymbol: { } local } => [local],
            IRecursivePatternOperation { DeclaredSymbol: { } local } => [local],
            IListPatternOperation { DeclaredSymbol: { } local } => [local],
            _ => [],
        })).Distinct(SymbolEqualityComparer.Default).Select(static (item, index) => (Item: item, Index: index))
            .ToImmutableDictionary(static pair => pair.Item, static pair => pair.Index, SymbolEqualityComparer.Default) is var bindings
        && operations.Select(operation => Shape.Of(operation, symbol => bindings.TryGetValue(symbol, out int ordinal) ? ordinal : null, currentMethod)).ToImmutableArray() is var steps
        && steps.All(static step => step.Kind is not OperationKind.None)
            ? new Body(method, steps, steps.Aggregate(0, static (hash, step) => (hash, step).GetHashCode()))
            : null;
}

public sealed class NestingDepthRule() : RuleSource(Descriptors.s_nestingDepth) {
    private static readonly ImmutableArray<SyntaxKind> s_levels = [
        SyntaxKind.ForStatement, SyntaxKind.ForEachStatement, SyntaxKind.ForEachVariableStatement, SyntaxKind.WhileStatement, SyntaxKind.DoStatement,
        SyntaxKind.SwitchStatement, SyntaxKind.SwitchExpression, SyntaxKind.IfStatement, SyntaxKind.ConditionalExpression,
        SyntaxKind.SimpleLambdaExpression, SyntaxKind.ParenthesizedLambdaExpression, SyntaxKind.AnonymousMethodExpression, SyntaxKind.LocalFunctionStatement,
    ];

    // --- [MATCHING]

    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        LanguageExtTypes package = LanguageExtTypes.For(compilation);
        ImmutableArray<ISymbol> none = package.Prelude?.GetMembers("None") ?? [];
        INamedTypeSymbol enumerable = compilation.GetSpecialType(SpecialType.System_Collections_Generic_IEnumerable_T);
        return [new SyntaxRule(s_levels, (node, analysis) => {
            bool Own(INamedTypeSymbol owner, ITypeSymbol type)
                => Same(owner.OriginalDefinition, type.OriginalDefinition)
                && (Same(owner.OriginalDefinition, package.Option) || owner.SpecialType is SpecialType.System_String
                    || owner.OriginalDefinition.AllInterfaces.Any(face => Same(face.OriginalDefinition, enumerable)));
            bool Held(ISymbol? symbol)
                => symbol switch {
                    IFieldSymbol { ContainingType.TypeKind: TypeKind.Enum, HasConstantValue: true, ConstantValue: var value } => Convert.ToDecimal(value, CultureInfo.InvariantCulture) is 0m,
                    { IsStatic: true } held when Among(held, none) => true,
                    IFieldSymbol { IsStatic: true } field => Own(field.ContainingType, field.Type),
                    IPropertySymbol { IsStatic: true, IsIndexer: false } property => Own(property.ContainingType, property.Type),
                    _ => false,
                };
            bool Valueless(ExpressionSyntax arm)
                => Unwrapped(arm) switch {
                    LiteralExpressionSyntax literal => literal.IsKind(SyntaxKind.NullLiteralExpression) || literal.IsKind(SyntaxKind.DefaultLiteralExpression),
                    DefaultExpressionSyntax or CollectionExpressionSyntax { Elements.Count: 0 } => true,
                    MemberAccessExpressionSyntax or SimpleNameSyntax => Held(analysis.SemanticModel.GetSymbolInfo(arm, analysis.CancellationToken).Symbol),
                    _ => false,
                };
            bool Control(SyntaxNode held)
                => held switch {
                    ForStatementSyntax or CommonForEachStatementSyntax or WhileStatementSyntax or DoStatementSyntax or SwitchStatementSyntax => true,
                    SwitchExpressionSyntax switched => switched.Arms is not [{ Pattern: VarPatternSyntax or DeclarationPatternSyntax { Type.IsVar: true }, WhenClause: null }],
                    IfStatementSyntax branch => branch.Parent is not ElseClauseSyntax,
                    ConditionalExpressionSyntax conditional => !Chained(conditional) && !Valueless(conditional.WhenTrue) && !Valueless(conditional.WhenFalse),
                    _ => false,
                };
            bool Conditioned(SyntaxNode held)
                => Path(held).Select(step => (Guards: Guarding(step.Owner, step.Child) && (step.Owner is not SwitchExpressionSyntax || Control(step.Owner)), Scope: Closure(step.Owner) || Control(step.Owner)))
                    .FirstOrDefault(static step => step.Guards || step.Scope).Guards;
            bool Level(SyntaxNode held)
                => (Control(held) || (Body(held) switch { BlockSyntax { Statements.Count: > 1 } => true, { } body => body.DescendantNodesAndSelf(static inner => !Closure(inner)).Any(Control), null => false }))
                && !Conditioned(held);
            return Level(node) && Path(node).Where(step => Holds(step.Owner, step.Child) && Level(step.Owner)).Take(4).Count() is 3
                ? [Diagnostic.Create(Descriptors.s_nestingDepth, node.GetFirstToken().GetLocation(), node.ToString().Split('\n')[0].TrimEnd(' ', '\t', '\r', '{'))]
                : [];
        })];
    }

    // --- [SHAPES]

    private static IEnumerable<(SyntaxNode Owner, SyntaxNode Child)> Path(SyntaxNode node)
        => node.Ancestors().Zip(node.AncestorsAndSelf(), static (owner, child) => (owner, child)).TakeWhile(static step => step.child is not (MemberDeclarationSyntax or AccessorDeclarationSyntax));

    private static bool Closure(SyntaxNode node) => node is AnonymousFunctionExpressionSyntax or LocalFunctionStatementSyntax;

    private static SyntaxNode? Body(SyntaxNode node)
        => node switch {
            AnonymousFunctionExpressionSyntax function => function.Body,
            LocalFunctionStatementSyntax function => (SyntaxNode?)function.Body ?? function.ExpressionBody,
            _ => null,
        };

    private static bool Chained(ConditionalExpressionSyntax conditional)
        => conditional.Ancestors().SkipWhile(static held => held is ParenthesizedExpressionSyntax).FirstOrDefault() is ConditionalExpressionSyntax outer
        && Unwrapped(outer.WhenFalse) == conditional;

    private static ExpressionSyntax Unwrapped(ExpressionSyntax expression) => expression is ParenthesizedExpressionSyntax { Expression: var inner } ? Unwrapped(inner) : expression;

    private static bool Holds(SyntaxNode owner, SyntaxNode child)
        => owner switch {
            ForStatementSyntax loop => loop.Statement == child,
            CommonForEachStatementSyntax loop => loop.Statement == child,
            WhileStatementSyntax loop => loop.Statement == child,
            DoStatementSyntax loop => loop.Statement == child,
            SwitchStatementSyntax => child is SwitchSectionSyntax,
            SwitchExpressionSyntax => child is SwitchExpressionArmSyntax,
            IfStatementSyntax branch => branch.Statement == child || branch.Else == child,
            ConditionalExpressionSyntax conditional => conditional.WhenTrue == child || conditional.WhenFalse == child,
            _ => Body(owner) == child,
        };

    private static bool Guarding(SyntaxNode owner, SyntaxNode child)
        => owner switch {
            IfStatementSyntax branch => branch.Condition == child,
            WhileStatementSyntax loop => loop.Condition == child,
            DoStatementSyntax loop => loop.Condition == child,
            ForStatementSyntax loop => loop.Condition == child || loop.Declaration == child || loop.Initializers.Contains(child) || loop.Incrementors.Contains(child),
            CommonForEachStatementSyntax loop => loop.Expression == child,
            SwitchStatementSyntax switched => switched.Expression == child,
            SwitchExpressionSyntax switched => switched.GoverningExpression == child,
            ConditionalExpressionSyntax conditional => conditional.Condition == child,
            _ => false,
        };
}
