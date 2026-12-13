using System.Collections.Immutable;
using System.Linq.Expressions;
using System.Runtime.CompilerServices;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DerivativeElementAnalyzer() : RuleAnalyzer(Descriptors.s_derivativeElement) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        INamedTypeSymbol? jet = types.GetOrCreateTypeByMetadataName("HyperJet.DDScalar");
        INamedTypeSymbol? expression = types.Resolved(typeof(Expression<>));
        INamedTypeSymbol? caller = types.Resolved(typeof(CallerArgumentExpressionAttribute));
        ImmutableDictionary<ISymbol, (int Size, string Direct)> extracts = (
            from type in jet?.ContainingNamespace.GetTypeMembers() ?? []
            where Same(type.ContainingAssembly, jet?.ContainingAssembly)
                && string.Equals(type.ContainingAssembly.Identity.Name, "HyperJet", StringComparison.Ordinal)
                && !Sourced(type) && type.IsValueType && type.TypeParameters.Length is 1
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
            select (Extract: (ISymbol)extract, Site: (Size: size, Direct: read.Name)))
            .ToImmutableDictionary(static row => row.Extract, static row => row.Site, SymbolEqualityComparer.Default);

        return extracts.IsEmpty ? [] : [new Rule.Operations<IArrayElementReferenceOperation>([OperationKind.ArrayElementReference], (indexed, _) =>
            Stripped(indexed.ArrayReference) is IInvocationOperation call
            && extracts.TryGetValue(call.TargetMethod.OriginalDefinition, out (int Size, string Direct) extract)
            && indexed.Indices.All(index => index.ConstantValue is { HasValue: true, Value: int at } && at >= 0 && at < extract.Size)
            && !Written(indexed)
            && Chain(indexed.Syntax.Parent, static parent => parent is ParenthesizedExpressionSyntax ? parent.Parent : null).LastOrDefault() is not RefExpressionSyntax
            && Consumer(indexed) is not (IAddressOfOperation or IArgumentOperation { Parameter.RefKind: not RefKind.None })
            && !CapturesText(indexed, caller) && Ancestor<IConversionOperation>(indexed, cast => Same(cast.Type, expression)) is null
            ? [Diagnostic.Create(Descriptors.s_derivativeElement, indexed.Syntax.GetLocation(), extract.Direct)]
            : [])];
    }
}
