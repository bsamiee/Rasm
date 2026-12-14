using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Reflection;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis;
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
                foreach (IGrouping<(bool, int, int, int), Body> bucket in bodies.GroupBy(static body => (body.Method.IsStatic, body.Method.Parameters.Length, body.Steps.Length, body.Hash)))
                    foreach (Diagnostic copied in Copies([.. bucket.OrderBy(static body => body.Method.Locations[0].SourceTree?.FilePath, StringComparer.Ordinal).ThenBy(static body => body.Method.Locations[0].SourceSpan.Start)]))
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
