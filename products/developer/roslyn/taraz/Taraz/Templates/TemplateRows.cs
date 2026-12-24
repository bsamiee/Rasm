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

    internal static CompilationStart Compile(CompilationStart host)
        => host.Table(static start => CompilationStart.For(start.Compilation.RemoveAllSyntaxTrees().AddSyntaxTrees(s_trees), start.Options));

    internal static IEnumerable<BoundTemplate> Bind(CompilationStart host, CancellationToken token) {
        CompilationStart rows = Compile(host);
        INamedTypeSymbol? ruleAttribute = rows.Compilation.Assembly.GetTypeByMetadataName("Taraz.Templates.RuleAttribute");
        INamedTypeSymbol? rowType = rows.Compilation.Assembly.GetTypeByMetadataName("Taraz.Templates.Template");
        return from tree in rows.Compilation.SyntaxTrees
               let unit = tree.GetCompilationUnitRoot(token)
               let declarations = unit.DescendantNodes().OfType<MethodDeclarationSyntax>().ToImmutableArray()
               where !declarations.IsEmpty
               let model = rows.Model(tree)
               where unit.Usings.All(directive => directive.Name is { } name && model.GetSymbolInfo(name, token).Symbol is not (null or IErrorTypeSymbol))
               from declaration in declarations
               let method = model.GetDeclaredSymbol(declaration, token)
               let rule = FindAttribute(method, ruleAttribute)?.ConstructorArguments is [{ Value: string id }] ? host.Descriptor(id) : null
               where rule is not null
               let body = model.GetOperation(declaration, token)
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
