using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;

namespace Taraz.CSharp.Projections;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

public sealed partial class IntermediateValueRule {
    private static AnalyzerAction.MemberReference? Partitions(CompilationStart host) {
        if (host.Type("T:QuikGraph.Collections.ForestDisjointSet`1") is null) return null;

        INamedTypeSymbol? graph = host.Type("T:QuikGraph.UndirectedGraph`2");
        INamedTypeSymbol? edge = host.Type("T:QuikGraph.SUndirectedEdge`1");
        ImmutableArray<ISymbol> vertices = host.Members("O:QuikGraph.UndirectedGraph`2.AddVertex", "O:QuikGraph.UndirectedGraph`2.AddVertexRange");
        ImmutableArray<ISymbol> edges = host.Members("O:QuikGraph.UndirectedGraph`2.AddEdge", "O:QuikGraph.UndirectedGraph`2.AddEdgeRange");
        IMethodSymbol? AddMethod(IOperation use, IInvocationOperation partition)
            => ExplicitParent(use) is IInvocationOperation { Instance: { } receiver, TargetMethod: var method } call && SkipConversions(receiver) == use && IsResultDiscarded(call)
                && ContainingBody(use) == ContainingBody(partition) && call.Syntax.SpanStart < partition.Syntax.SpanStart && (IsOneOf(method, vertices) || IsOneOf(method, edges))
                    ? method
                    : null;

        return PartialReads(
            host,
            host.Members("O:QuikGraph.Algorithms.AlgorithmExtensions.ConnectedComponents"),
            (operation, analysis) => operation is IInvocationOperation call && Receiver(call) is { } receiver
                && SkipConversions(receiver) is ILocalReferenceOperation { Local: { Type: INamedTypeSymbol { TypeArguments: [_, var edgeType] } graphType } local } read
                && IsSame(graphType, graph) && IsSame(edgeType, edge)
                && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(read)
                    is [IObjectCreationOperation { Arguments.IsEmpty: true, Initializer: null, Type: var createdType } creation]
                && SymbolEqualityComparer.Default.Equals(createdType, graphType)
                && FirstAncestor<IBlockOperation>(creation)?.Syntax == FirstAncestor<IBlockOperation>(call)?.Syntax
                && References(call, local).Where(use => use != read).Select(use => AddMethod(use, call)).ToImmutableArray() is [{ } first, ..] additions
                && IsOneOf(first, vertices) && additions.Any(method => IsOneOf(method, edges)) && !additions.Contains(null)
                    ? (read.Syntax.GetLocation(), local.Name, "union the pairs with `ForestDisjointSet<T>`", [])
                    : null);
    }

    private static AnalyzerAction.MemberReference? Windows(CompilationStart host) {
        if (host.Type("T:SuperLinq.SuperEnumerable") is not { } superEnumerable) return null;

        ImmutableArray<IMethodSymbol> fullWindows = GetMethods(superEnumerable, "Window");
        ImmutableArray<IMethodSymbol> windows = [.. fullWindows, .. GetMethods(superEnumerable, "WindowLeft", "WindowRight")];
        ImmutableArray<(IMethodSymbol Window, IMethodSymbol Projection)> projections = [
            .. from window in windows
               where InAssemblyOf(window, superEnumerable) && window is { Arity: 1, Parameters: [_, { Type.SpecialType: SpecialType.System_Int32 }] }
               from projected in windows
               where string.Equals(projected.Name, window.Name, StringComparison.Ordinal)
                   && projected is { Arity: 2, Parameters: [_, { Type.SpecialType: SpecialType.System_Int32 }, { Type.TypeKind: TypeKind.Delegate }] }
               select (window, projected),
        ];
        if (projections.IsEmpty) return null;

        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        INamedTypeSymbol? enumerable = host.Type(typeof(Enumerable));
        INamedTypeSymbol? immutable = host.Type(typeof(ImmutableArray<>));
        IPropertySymbol? item = host.Type(typeof(IList<>))?.GetMembers().OfType<IPropertySymbol>().SingleOrDefault(static property => property.IsIndexer);
        ImmutableArray<IMethodSymbol> views = [.. GetMethods(package.Seq, "AsIterable", "AsEnumerable"), .. GetMethods(enumerable, nameof(Enumerable.AsEnumerable))];
        ImmutableArray<IMethodSymbol> copies = [
            .. GetMethods(enumerable, nameof(Enumerable.ToArray), nameof(Enumerable.ToList)), .. GetMethods(host.Type(typeof(ImmutableArray)), nameof(ImmutableArray.ToImmutableArray)),
        ];
        ImmutableArray<IMethodSymbol> select = GetMethods(enumerable, nameof(Enumerable.Select));
        ImmutableArray<IMethodSymbol> toSeq = GetMethods(package.Prelude, "toSeq");
        IMethodSymbol? strict = GetMethods(package.Seq, "Strict").SingleOrDefault(static method => method.Parameters.IsEmpty);

        bool IsStable(IOperation value)
            => SkipConversions(value) switch {
                IInvocationOperation call when IsSame(call.TargetMethod, strict) => true,
                IInvocationOperation view when IsOneOf(view.TargetMethod, views) && Receiver(view) is { } source => IsStable(source),
                { Type: IArrayTypeSymbol { IsSZArray: true } } => true,
                ICollectionExpressionOperation { Type: var type } when IsSame(type, package.Seq) => true,
                var source => IsSame(source.Type, immutable),
            };

        bool ReadsElements(IOperation operation, IParameterSymbol window, int size)
            => operation switch {
                IParameterReferenceOperation reference => !IsSame(reference.Parameter, window)
                    || (reference.Parent is IPropertyReferenceOperation property && property.Instance == reference && IsSame(property.Property, item)),
                IPropertyReferenceOperation {
                    Instance: IParameterReferenceOperation reference,
                    Arguments: [{ Value.ConstantValue: { HasValue: true, Value: int index } }],
                } property
                    => IsSame(reference.Parameter, window) && IsSame(property.Property, item) && index >= 0 && index < size,
                IBinaryOperation binary => binary.OperatorMethod is null,
                IUnaryOperation unary => unary.OperatorMethod is null,
                IConversionOperation conversion => conversion.OperatorMethod is null,
                IFieldReferenceOperation field => field.Field.IsConst || field.Field.ContainingType.IsTupleType,
                ILocalReferenceOperation or ITupleOperation or ILiteralOperation or IArgumentOperation or IParenthesizedOperation => true,
                _ => false,
            };

        bool IsCopied(IInvocationOperation projected)
            => ExplicitParent(projected) switch {
                ISpreadOperation { Parent: ICollectionExpressionOperation } => true,
                IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation next } => IsOneOf(next.TargetMethod, copies)
                    || (IsOneOf(next.TargetMethod, toSeq) && ExplicitParent(next) is IInvocationOperation { Instance: { } instance, TargetMethod: var method }
                        && SkipConversions(instance) == next && IsSame(method, strict)),
                _ => false,
            };

        return PartialReads(host, [.. projections.Select(static pair => pair.Window)], (operation, _)
            => operation is IInvocationOperation call
                && projections.First(pair => IsSame(pair.Window, call.TargetMethod)) is var (overload, projection)
                && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 1) is { Value.ConstantValue: { HasValue: true, Value: int size and > 0 } } width
                && Argument(call, ordinal: 0) is { } source && IsStable(source)
                && ExplicitParent(call) is IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation projected }
                && IsOneOf(projected.TargetMethod, select)
                && projected.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 1) is { } selector
                && Lambda(selector.Value) is { Symbol.Parameters: [var window], Body.Operations: [IReturnOperation { ReturnedValue: { } value }] }
                && (IsOneOf(overload, fullWindows) ? size : 1) is var guaranteed
                && value.DescendantsAndSelf().All(part => ReadsElements(part, window, guaranteed))
                && IsCopied(projected)
                    ? (NameLocation(call), call.TargetMethod.Name, $"pass the projection to the `{projection.Name}` overload that reuses one buffer",
                        [Edits.Replace(projected.Syntax, $"{source}.{projection}({(width, projection.Parameters[1])}, {(selector, projection.Parameters[2])})")])
                    : null);
    }
}
