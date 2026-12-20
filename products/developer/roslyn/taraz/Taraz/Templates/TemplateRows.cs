using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class TemplateRows {
    private static readonly ImmutableArray<SyntaxTree> s_trees = ParseResources();

    private static ImmutableArray<SyntaxTree> ParseResources() {
        CSharpParseOptions options = new(LanguageVersion.Preview);
        return [
            CSharpSyntaxTree.ParseText($"global using {typeof(Delegate).Namespace};", options, cancellationToken: CancellationToken.None),
            .. typeof(TemplateRows).Assembly.GetManifestResourceNames().Where(static name => string.Equals(Path.GetExtension(name), ".cs", StringComparison.Ordinal))
                .OrderBy(static name => name, StringComparer.Ordinal).Select(name => CSharpSyntaxTree.ParseText(Read(name), options, name, cancellationToken: CancellationToken.None)),
        ];
    }

    internal static Compilation Compile(CompilationStart host, CancellationToken token) {
        Compilation rows = host.Compilation.RemoveAllSyntaxTrees().AddSyntaxTrees(s_trees);
        return rows.RemoveSyntaxTrees(rows.SyntaxTrees.Skip(1).Where(tree => tree.GetCompilationUnitRoot(token).Usings is { Count: > 0 } usings
            && rows.GetSemanticModel(tree) is var model
            && usings.Any(directive => directive.Name is not { } name || model.GetSymbolInfo(name, token).Symbol is null or IErrorTypeSymbol)));
    }

    internal static IEnumerable<BoundTemplate> Bind(CompilationStart host, CancellationToken token) {
        Compilation compilation = Compile(host, token);
        INamedTypeSymbol? ruleAttribute = compilation.Assembly.GetTypeByMetadataName("Taraz.Templates.RuleAttribute");
        INamedTypeSymbol? rowType = compilation.Assembly.GetTypeByMetadataName("Taraz.Templates.Template");
        return from type in CallGraph.Types(compilation.Assembly.GlobalNamespace)
               from method in type.GetMembers().OfType<IMethodSymbol>()
               let rule = FindAttribute(method, ruleAttribute)?.ConstructorArguments is [{ Value: string id }] ? host.Descriptor(id) : null
               where rule is not null
               from reference in method.DeclaringSyntaxReferences
               let body = compilation.GetSemanticModel(reference.SyntaxTree).GetOperation(reference.GetSyntax(token), token)
               from row in body.Descendants(part => part is not IObjectCreationOperation creation || !IsSame(creation.Type, rowType)).OfType<IObjectCreationOperation>()
               where IsSame(row.Type, rowType)
               let inputs = CallGraph.Inputs(row)
               where inputs.Length > 1
               let output = Lambda(inputs[0])
               where output is not null && Resolved(output)
               let replacement = new TemplateReplacement(method, output, token)
               from input in inputs.Skip(1)
               from pattern in input.DescendantsAndSelf(static part => part is not IAnonymousFunctionOperation).OfType<IAnonymousFunctionOperation>()
               where Resolved(pattern)
               let template = new BoundTemplate(rule, pattern, replacement)
               where template.IsComplete
               select template;
    }

    private static bool Resolved(IAnonymousFunctionOperation lambda)
        => lambda.Syntax is LambdaExpressionSyntax && lambda.Symbol.Parameters.All(static parameter => parameter.Type is not IErrorTypeSymbol)
            && !lambda.Descendants().Any(static operation => operation is IInvalidOperation || operation.Type is IErrorTypeSymbol);

    private static SourceText Read(string name) {
        using Stream stream = typeof(TemplateRows).Assembly.GetManifestResourceStream(name);
        return SourceText.From(stream);
    }
}
