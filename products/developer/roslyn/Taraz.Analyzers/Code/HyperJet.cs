using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class DerivativeElementRule() : RuleSource(Descriptors.s_derivativeElement) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        INamedTypeSymbol? package = host.Type("T:HyperJet.DDScalar");
        ImmutableDictionary<ISymbol, (int Size, IMethodSymbol Direct)> extracts = (
            from type in package?.ContainingNamespace.GetTypeMembers() ?? []
            where Shipped(type, package) && type.IsValueType && type.TypeParameters.Length is 1
            from size in type.GetMembers("Size").OfType<IFieldSymbol>().Where(static field => field.IsConst).Select(static field => field.ConstantValue).OfType<int>()
            where size > 0
            let scalar = type.TypeParameters[0]
            from form in new[] { (Extract: "GetGradient", Read: "G", Rank: 1), (Extract: "GetHessian", Read: "H", Rank: 2) }
            from read in Members(type, form.Read)
            where read.IsReadOnly && Same(read.ReturnType, scalar) && read.Parameters.Length == form.Rank
                && read.Parameters.All(static parameter => parameter.Type.SpecialType is SpecialType.System_Int32 && parameter.RefKind is RefKind.None)
            from extract in Members(type, form.Extract)
            where extract.IsReadOnly && extract.Parameters.IsEmpty && extract.ReturnType is IArrayTypeSymbol { Rank: var rank, ElementType: var element }
                && rank == form.Rank && Same(element, scalar)
            select (Extract: (ISymbol)extract, Site: (Size: size, Direct: read)))
            .ToImmutableDictionary(static row => row.Extract, static row => row.Site, SymbolEqualityComparer.Default);
        return [
            new Rule.Call([.. extracts.Keys], (found, analysis) => {
                if (found is IInvocationOperation { Instance: { } held, Parent: IArrayElementReferenceOperation indexed, SemanticModel: { } model } call
                    && indexed.ArrayReference == call
                    && extracts.TryGetValue(Declaration(call.TargetMethod), out (int Size, IMethodSymbol Direct) extract)
                    && indexed.Indices.All(index => index.ConstantValue is { HasValue: true, Value: int at } && at >= 0 && at < extract.Size)
                    && !Written(indexed)
                    && Chain(indexed.Syntax.Parent, static parent => parent is ParenthesizedExpressionSyntax ? parent.Parent : null).LastOrDefault() is not RefExpressionSyntax
                    && Consumer(indexed) is not (IAddressOfOperation or IArgumentOperation { Parameter.RefKind: not RefKind.None })
                    && !Quoted(indexed, host))
                    analysis.ReportDiagnostic(Descriptors.s_derivativeElement.With(
                        indexed.Syntax.GetLocation(), model, Direct(indexed, held, extract.Direct), analysis.CancellationToken, extract.Direct.Name));
            }),
        ];
    }

    private static ImmutableArray<Edit> Direct(IArrayElementReferenceOperation indexed, IOperation held, IMethodSymbol direct)
        => indexed.Indices switch {
            [var at] => [Edits.Replace(indexed.Syntax, $"{held}.{direct}({at})")],
            [var row, var column] => [Edits.Replace(indexed.Syntax, $"{held}.{direct}({row}, {column})")],
            _ => [],
        };
}
