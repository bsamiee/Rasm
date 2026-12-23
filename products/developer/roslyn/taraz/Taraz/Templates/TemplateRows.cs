using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class TemplateRows(CompilationStart host) {
    private static readonly ImmutableArray<SyntaxTree> s_trees = ParseResources();

    internal CompilationStart Rows { get; } = CompilationStart.For(host.Compilation.RemoveAllSyntaxTrees().AddSyntaxTrees(s_trees), host.Options);

    private static ImmutableArray<SyntaxTree> ParseResources() {
        CSharpParseOptions options = new(LanguageVersion.Preview);
        return [
            CSharpSyntaxTree.ParseText($"global using {typeof(Delegate).Namespace};", options, cancellationToken: CancellationToken.None),
            .. typeof(TemplateRows).Assembly.GetManifestResourceNames().Where(static name => string.Equals(Path.GetExtension(name), ".cs", StringComparison.Ordinal))
                .OrderBy(static name => name, StringComparer.Ordinal).Select(name => CSharpSyntaxTree.ParseText(Read(name), options, name, cancellationToken: CancellationToken.None)),
        ];
    }

    internal static IEnumerable<BoundTemplate> Bind(CompilationStart host, CancellationToken token) {
        CompilationStart rows = host.Table(static start => new TemplateRows(start)).Rows;
        IAssemblySymbol assembly = rows.Compilation.Assembly;
        INamedTypeSymbol? ruleAttribute = assembly.GetTypeByMetadataName("Taraz.Templates.RuleAttribute");
        INamedTypeSymbol? rowType = assembly.GetTypeByMetadataName("Taraz.Templates.Template");
        return from type in CallGraph.Types(assembly.GlobalNamespace)
               where type.DeclaringSyntaxReferences.All(reference => reference.SyntaxTree.GetCompilationUnitRoot(token).Usings.All(directive
                   => directive.Name is { } name && rows.Model(reference.SyntaxTree).GetSymbolInfo(name, token).Symbol is not (null or IErrorTypeSymbol)))
               from method in type.GetMembers().OfType<IMethodSymbol>()
               let rule = FindAttribute(method, ruleAttribute)?.ConstructorArguments is [{ Value: string id }] ? host.Descriptor(id) : null
               where rule is not null
               from reference in method.DeclaringSyntaxReferences
               let body = rows.Operation(reference.GetSyntax(token), token)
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
