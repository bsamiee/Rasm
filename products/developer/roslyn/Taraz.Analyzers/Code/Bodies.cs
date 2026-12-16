using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Diagnostics.CodeAnalysis;
using System.Reflection;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class DuplicateBodyRule() : RuleSource(Descriptors.s_duplicateBody) {

    // --- [MATCHING]

    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        IMethodSymbol? current = Members(host.Type(typeof(MethodBase)), nameof(MethodBase.GetCurrentMethod)).FirstOrDefault();
        return [new Rule.Type(scope => {
            if (!((INamedTypeSymbol)scope.Symbol).GetMembers().OfType<IMethodSymbol>().Where(Candidate).Skip(1).Any()) return;

            IMethodSymbol? entry = scope.Compilation.GetEntryPoint(scope.CancellationToken);
            ConcurrentBag<Body> bodies = [];
            scope.RegisterOperationBlockAction(block => {
                if (block.OwningSymbol is IMethodSymbol method && !Same(method, entry)
                    && Same(method.ContainingType, scope.Symbol) && Read(method, block.OperationBlocks, current) is { } body)
                    bodies.Add(body);
            });
            scope.RegisterSymbolEndAction(end => {
                foreach (Diagnostic copied in
                    from groupRows in bodies.OrderBy(static body => body.Method.Locations[0].SourceTree?.FilePath, StringComparer.Ordinal)
                        .ThenBy(static body => body.Method.Locations[0].SourceSpan.Start).GroupBy(static body => body)
                    let origin = groupRows.Key.Method
                    from copy in groupRows.Skip(1).Select(static body => body.Method)
                    where !string.Equals(copy.Name, origin.Name, StringComparison.Ordinal)
                    select Diagnostic.Create(Descriptors.s_duplicateBody, copy.Locations[0], [origin.Locations[0]], copy.Name, origin.Name))
                    end.ReportDiagnostic(copied);
            });
        })];
    }

    private sealed record Body(IMethodSymbol Method, ImmutableArray<Shape> Steps) {
        private readonly int _hash = Steps.Aggregate((Method.IsStatic, Method.IsReadOnly, Method.Parameters.Length).GetHashCode(),
            static (hash, step) => (hash, step).GetHashCode());

        public override int GetHashCode() => _hash;

        public bool Equals([NotNullWhen(true)] Body? other)
            => other is not null && _hash == other._hash && Method.IsStatic == other.Method.IsStatic && Method.IsReadOnly == other.Method.IsReadOnly
            && Method.Parameters.Length == other.Method.Parameters.Length
            && SymbolEqualityComparer.IncludeNullability.Equals(Method.ReturnType, other.Method.ReturnType)
            && Method.ReturnNullableAnnotation == other.Method.ReturnNullableAnnotation
            && Method.Parameters.Zip(other.Method.Parameters, static (left, right) => left.NullableAnnotation == right.NullableAnnotation
                && SymbolEqualityComparer.IncludeNullability.Equals(left.Type, right.Type)).All(static same => same)
            && Steps.SequenceEqual(other.Steps);
    }

    // --- [BINDINGS]

    private static bool Candidate(IMethodSymbol method)
        => method is {
            MethodKind: MethodKind.Ordinary, DeclaredAccessibility: Accessibility.Private or Accessibility.Internal,
            IsAsync: false, IsVirtual: false, IsOverride: false, IsPartialDefinition: false, PartialDefinitionPart: null, Arity: 0,
            ReturnsByRef: false, ReturnsByRefReadonly: false, ExplicitInterfaceImplementations.IsEmpty: true, IsImplicitlyDeclared: false,
        } && !Contracted(method);

    private static Body? Read(IMethodSymbol method, ImmutableArray<IOperation> blocks, IMethodSymbol? current)
        => Candidate(method)
        && method.GetAttributes().IsEmpty && method.GetReturnTypeAttributes().IsEmpty
        && method.Parameters.All(static parameter => parameter is { RefKind: RefKind.None, ScopedKind: ScopedKind.None, IsParams: false, IsOptional: false } && parameter.GetAttributes().IsEmpty)
        && blocks is [var held] && (held is IMethodBodyOperation body ? body.BlockBody ?? body.ExpressionBody : held as IBlockOperation) is { } root
        && root.DescendantsAndSelf().ToImmutableArray() is var operations
        && operations.Where(static step => step is IBinaryOperation or IUnaryOperation or IInvocationOperation or IObjectCreationOperation or IConditionalOperation
            or ISwitchExpressionOperation or IAssignmentOperation or IWithOperation or IInterpolationOperation).Skip(1).Any()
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
        && operations.Select(operation => Shape.Of(operation, symbol => bindings.TryGetValue(symbol, out int ordinal) ? ordinal : null, current)).ToImmutableArray() is var steps
        && steps.All(static step => step.Kind is not OperationKind.None)
            ? new Body(method, steps)
            : null;
}

public sealed class NestingDepthRule() : RuleSource(Descriptors.s_nestingDepth) {
    private static readonly ImmutableArray<SyntaxKind> s_members = [
        SyntaxKind.MethodDeclaration, SyntaxKind.ConstructorDeclaration, SyntaxKind.DestructorDeclaration, SyntaxKind.OperatorDeclaration,
        SyntaxKind.ConversionOperatorDeclaration, SyntaxKind.PropertyDeclaration, SyntaxKind.IndexerDeclaration, SyntaxKind.EventDeclaration,
        SyntaxKind.FieldDeclaration, SyntaxKind.EventFieldDeclaration, SyntaxKind.GlobalStatement,
    ];

    // --- [MATCHING]

    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
        => [
            new Rule.Syntax(s_members, static (member, analysis) => {
                SourceText source = member.SyntaxTree.GetText(analysis.CancellationToken);
                foreach (SyntaxNode scope in Depth.Past(member)) {
                    int start = scope.SpanStart;
                    int end = Math.Min(scope.Span.End, source.Lines.GetLineFromPosition(start).End);
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_nestingDepth, scope.GetFirstToken().GetLocation(),
                        source.ToString(TextSpan.FromBounds(start, end)).TrimEnd(' ', '\t', '{')));
                }
            }),
        ];
}
