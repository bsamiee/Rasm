using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class SvdVectorsRule() : RuleSource(Descriptors.s_svdVectors) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        INamedTypeSymbol? package = host.Type("T:MathNet.Numerics.LinearAlgebra.Matrix`1");
        ImmutableArray<ISymbol> spectrum = host.Members(
            "P:MathNet.Numerics.LinearAlgebra.Factorization.Svd`1.S",
            "P:MathNet.Numerics.LinearAlgebra.Factorization.Svd`1.Rank",
            "P:MathNet.Numerics.LinearAlgebra.Factorization.Svd`1.L2Norm",
            "P:MathNet.Numerics.LinearAlgebra.Factorization.Svd`1.ConditionNumber");
        ImmutableArray<INamedTypeSymbol> queries = [.. new[] { host.Type(typeof(Enumerable)), host.Table(static held => new LanguageExtTypes(held)).Fin }
            .OfType<INamedTypeSymbol>()];
        bool UsesSpectrum(IOperation value)
            => Chain(value,
                    static held => held.Parent is IConversionOperation { Conversion.IsIdentity: true, OperatorMethod: null } or IParenthesizedOperation ? held.Parent : null)
                    .Last() is var provided
                && provided.Parent switch {
                    IPropertyReferenceOperation property
                        => property.Instance == provided && Overridden(property.Property).Any(member => Among(member, spectrum)) && !Quoted(value, host),
                    IConditionalAccessOperation { Operation: var input, WhenNotNull: IPropertyReferenceOperation property }
                        => input == provided && Overridden(property.Property).Any(member => Among(member, spectrum)) && !Quoted(value, host),
                    _ => false,
                };
        bool LocalOnly(IInvocationOperation call, ILocalSymbol local)
            => References(call, local).Where(static read => !Inside<INameOfOperation>(read)).ToImmutableArray() is { IsEmpty: false } reads
            && reads.All(UsesSpectrum);
        bool QueryOnly(IInvocationOperation call, SemanticModel model, CancellationToken token)
            => call.Syntax.Parent is LetClauseSyntax let
            && let.FirstAncestorOrSelf<QueryExpressionSyntax>() is { } query
            && model.GetDeclaredSymbol(let, token) is IRangeVariableSymbol range
            && model.GetOperation(query, token) is ITranslatedQueryOperation { Operation: IInvocationOperation first }
            && Chain(first, static step => Receiver(step) is { } receiver && Stripped(receiver) is IInvocationOperation { IsImplicit: true } previous ? previous : null)
                .All(step => Among(step.TargetMethod.ContainingType, queries))
            && query.DescendantNodes().OfType<IdentifierNameSyntax>()
                .Where(name => string.Equals(name.Identifier.ValueText, range.Name, StringComparison.Ordinal) && Same(model.GetSymbolInfo(name, token).Symbol, range))
                .ToImmutableArray() is { IsEmpty: false } reads
            && reads.All(name => name.Parent is MemberAccessExpressionSyntax { Expression: var subject } access && subject == name
                && model.GetOperation(access, token) is IPropertyReferenceOperation property
                && Overridden(property.Property).Any(member => Among(member, spectrum)) && !Quoted(property, host));
        return [
            new Rule.Call(host.Members("M:MathNet.Numerics.LinearAlgebra.Matrix`1.Svd(System.Boolean)"), (found, analysis) => {
                if (found is IInvocationOperation {
                        Arguments: [{ Value: { ConstantValue: { HasValue: true, Value: true } } vectors } supplied], SemanticModel: { } model,
                    } call
                    && Shipped(call.TargetMethod, package)
                    && !Quoted(call, host)
                    && (UsesSpectrum(call)
                        || (call.Parent is IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol: { RefKind: RefKind.None } local } }
                            && LocalOnly(call, local))
                        || QueryOnly(call, model, analysis.CancellationToken)))
                    analysis.ReportDiagnostic(Descriptors.s_svdVectors.With(
                        Named(call), model, supplied.ArgumentKind is ArgumentKind.Explicit ? [Edits.Replace(vectors.Syntax, $"false")] : [], analysis.CancellationToken));
            }),
        ];
    }
}
