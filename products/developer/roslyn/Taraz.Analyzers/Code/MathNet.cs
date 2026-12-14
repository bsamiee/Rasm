using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class SvdVectorsRule() : RuleSource(Descriptors.s_svdVectors) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        IMethodSymbol? svd = Declared(compilation, "M:MathNet.Numerics.LinearAlgebra.Matrix`1.Svd(System.Boolean)").OfType<IMethodSymbol>().SingleOrDefault();
        ImmutableArray<ISymbol> spectrum = Declared(compilation,
            "P:MathNet.Numerics.LinearAlgebra.Factorization.Svd`1.S",
            "P:MathNet.Numerics.LinearAlgebra.Factorization.Svd`1.Rank",
            "P:MathNet.Numerics.LinearAlgebra.Factorization.Svd`1.L2Norm",
            "P:MathNet.Numerics.LinearAlgebra.Factorization.Svd`1.ConditionNumber");
        ImmutableArray<ISymbol> queries = Declared(compilation, "T:System.Linq.Enumerable", "T:LanguageExt.Fin`1");
        bool UsesSpectrum(IOperation value)
            => Chain(value, static held => held.Parent is IConversionOperation { Conversion.IsIdentity: true, OperatorMethod: null } or IParenthesizedOperation
                    ? held.Parent : null).Last() is var provided
                && provided.Parent switch {
                    IPropertyReferenceOperation property => property.Instance == provided && Among(property.Property, spectrum) && !Quoted(value),
                    IConditionalAccessOperation { Operation: var input, WhenNotNull: IPropertyReferenceOperation property } =>
                        input == provided && Among(property.Property, spectrum) && !Quoted(value),
                    _ => false,
                };
        bool LocalOnly(IInvocationOperation call, ILocalSymbol local) => References(call, local) is var reads && reads.Any() && reads.All(UsesSpectrum);
        bool QueryOnly(IInvocationOperation call, SemanticModel model, CancellationToken token)
            => call.Syntax.Parent is LetClauseSyntax let
            && let.FirstAncestorOrSelf<QueryExpressionSyntax>() is { } query
            && model.GetDeclaredSymbol(let, token) is IRangeVariableSymbol range
            && model.GetOperation(query, token) is ITranslatedQueryOperation { Operation: IInvocationOperation first }
            && Chain(first, static step => Receiver(step) is { } receiver && Stripped(receiver) is IInvocationOperation { IsImplicit: true } previous ? previous : null)
                .All(step => Among(step.TargetMethod.ContainingType, queries))
            && query.DescendantNodes().OfType<IdentifierNameSyntax>()
                .Where(name => string.Equals(name.Identifier.ValueText, range.Name, StringComparison.Ordinal) && Same(model.GetSymbolInfo(name, token).Symbol, range)).ToImmutableArray() is { IsEmpty: false } reads
            && reads.All(name => name.Parent is MemberAccessExpressionSyntax { Expression: var subject } access && subject == name
                && model.GetOperation(access, token) is IPropertyReferenceOperation property && Among(property.Property, spectrum) && !Quoted(property));
        return !Shipped(svd, "MathNet.Numerics") ? [] : [new Rule.Members<IInvocationOperation>([svd], (call, analysis) =>
            call is { Arguments: [{ Value: { ConstantValue: { HasValue: true, Value: true } } vectors } supplied], Syntax: InvocationExpressionSyntax { Expression: var callee } }
            && SymbolEqualityComparer.Default.Equals(call.TargetMethod.ContainingAssembly, svd.ContainingAssembly)
            && !Quoted(call)
            && (UsesSpectrum(call)
                || (call.Parent is IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol: { RefKind: RefKind.None } local } } && LocalOnly(call, local))
                || (call.SemanticModel is { } model && QueryOnly(call, model, analysis.CancellationToken)))
            && (supplied.ArgumentKind is ArgumentKind.Explicit ? (vectors.Syntax, FormattableStringFactory.Create("false")) : (call.Syntax, (FormattableString)$"{callee}(false)")) is var (target, written)
                ? [Edit.Report(Descriptors.s_svdVectors, Named(call), target.GetLocation(), written)]
                : [])];
    }
}
