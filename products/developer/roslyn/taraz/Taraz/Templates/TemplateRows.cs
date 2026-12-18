using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class TemplateRows {
    private static readonly CSharpParseOptions s_options = new(LanguageVersion.Preview);

    private static readonly ImmutableArray<SyntaxTree> s_trees = [
        CSharpSyntaxTree.ParseText("global using System;", s_options, cancellationToken: CancellationToken.None),
        .. typeof(TemplateRows).Assembly.GetManifestResourceNames()
            .Where(static name => name.EndsWith(".cs", StringComparison.Ordinal))
            .OrderBy(static name => name, StringComparer.Ordinal)
            .Select(static name => CSharpSyntaxTree.ParseText(Read(name), s_options, name, cancellationToken: CancellationToken.None)),
    ];

    internal static Compilation Compile(CompilationStart host, CancellationToken token) {
        Compilation rows = host.Compilation.RemoveAllSyntaxTrees().AddSyntaxTrees(s_trees);
        return rows.RemoveSyntaxTrees(rows.SyntaxTrees.Skip(1).Where(tree => tree.GetCompilationUnitRoot(token).Usings is { Count: > 0 } usings
            && rows.GetSemanticModel(tree) is var model
            && usings.Any(directive => directive.Name is not { } name || model.GetSymbolInfo(name, token).Symbol is null or IErrorTypeSymbol)));
    }

    internal static IEnumerable<BoundTemplate> Bind(CompilationStart host, CancellationToken token) {
        Compilation compilation = Compile(host, token);
        INamedTypeSymbol? ruleAttribute = compilation.Assembly.GetTypeByMetadataName("Taraz.Templates.RuleAttribute");
        return from tree in compilation.SyntaxTrees.Skip(1)
               let methods = tree.GetRoot(token).DescendantNodes().OfType<MethodDeclarationSyntax>().ToImmutableArray()
               where !methods.IsEmpty
               let model = compilation.GetSemanticModel(tree)
               from method in methods
               let owner = model.GetDeclaredSymbol(method, token)
               where owner is not null
               from attribute in owner.GetAttributes()
               where IsSame(attribute.AttributeClass, ruleAttribute)
               let rule = attribute.ConstructorArguments is [{ Value: string id }] ? host.Descriptor(id) : null
               where rule is not null
               from element in (method.ExpressionBody?.Expression as CollectionExpressionSyntax)?.Elements.OfType<ExpressionElementSyntax>() ?? []
               let arguments = element.Expression is BaseObjectCreationExpressionSyntax { ArgumentList.Arguments: { Count: > 1 } list } ? list : default
               where arguments.Count > 1
               let replacement = model.GetOperation(arguments[0].Expression, token) as IAnonymousFunctionOperation
               where replacement is not null && BoundTemplate.IsResolved(replacement)
               from item in arguments.Skip(1)
               let pattern = model.GetOperation(item.Expression, token) as IAnonymousFunctionOperation
               where pattern is not null && BoundTemplate.IsResolved(pattern)
               let template = new BoundTemplate(rule, owner, pattern, replacement, token)
               where template.IsComplete
               select template;
    }

    private static SourceText Read(string name) {
        using Stream stream = typeof(TemplateRows).Assembly.GetManifestResourceStream(name);
        return SourceText.From(stream);
    }
}
