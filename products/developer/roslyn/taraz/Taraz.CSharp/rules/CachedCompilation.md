# [TRZ3138]

Generator pipeline value holds compilation objects, extract the strings and numbers it reads.

Analysis follows outputs of pipeline steps through tuples, collections, fields, and closed record hierarchies. Symbols read inside a step and dropped there are left alone.

## [01]-[REPORTS]

```csharp
IncrementalValuesProvider<INamedTypeSymbol> types = context.SyntaxProvider.CreateSyntaxProvider(
    static (node, _) => node is ClassDeclarationSyntax,
    static (found, token) => (INamedTypeSymbol)found.SemanticModel.GetDeclaredSymbol(found.Node, token)!);
```

## [02]-[KEEPS]

```csharp
IncrementalValuesProvider<string> names = context.SyntaxProvider.CreateSyntaxProvider(
    static (node, _) => node is ClassDeclarationSyntax,
    static (found, token) => found.SemanticModel.GetDeclaredSymbol(found.Node, token)!.ToDisplayString());
```
