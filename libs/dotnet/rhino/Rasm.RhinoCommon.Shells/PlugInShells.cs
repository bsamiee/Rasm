using System.Collections.Immutable;
using System.Globalization;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;

namespace Rasm.RhinoCommon.Shells;

// --- [COMPOSITION] ---------------------------------------------------------------------

[Generator(LanguageNames.CSharp)]
public sealed class PlugInShells : IIncrementalGenerator {

    // --- [SHELLS]

    private const string Entry = "PlugInEntry";

    private static readonly SymbolDisplayFormat s_shown = SymbolDisplayFormat.MinimallyQualifiedFormat.AddMiscellaneousOptions(SymbolDisplayMiscellaneousOptions.IncludeNullableReferenceTypeModifier);

    private static readonly SymbolDisplayFormat s_signature = s_shown
        .WithKindOptions(SymbolDisplayKindOptions.None)
        .WithMemberOptions(SymbolDisplayMemberOptions.IncludeType | SymbolDisplayMemberOptions.IncludeParameters | SymbolDisplayMemberOptions.IncludeRef)
        .WithParameterOptions(SymbolDisplayParameterOptions.IncludeType | SymbolDisplayParameterOptions.IncludeName | SymbolDisplayParameterOptions.IncludeParamsRefOut);

    private static readonly SymbolDisplayFormat s_called = s_shown
        .WithKindOptions(SymbolDisplayKindOptions.None)
        .WithMemberOptions(SymbolDisplayMemberOptions.IncludeParameters)
        .WithParameterOptions(SymbolDisplayParameterOptions.IncludeName);

    public void Initialize(IncrementalGeneratorInitializationContext context) {
        IncrementalValueProvider<(Compilation Compilation, (string Body, ImmutableArray<(string Type, string? Exposed)> Shells) Declared)> scope = context.CompilationProvider.Combine(
            context.AnalyzerConfigOptionsProvider.Select(static (options, _) => (
                options.GlobalOptions.TryGetValue("build_property.PlugInBody", out string? body) ? body : "",
                (options.GlobalOptions.TryGetValue("build_property.PlugInShellTypes", out string? types) ? types.Split(['|'], StringSplitOptions.RemoveEmptyEntries) : [])
                    .Select(static row => row.Trim()).Select(static row => row.Split('=') is { Length: 2 } parts ? (parts[0], parts[1]) : (row, null)).ToImmutableArray())));
        IncrementalValueProvider<(Compilation Compilation, ImmutableArray<(IMethodSymbol Method, string? Exposed)> Binds)> bodies = scope.Select(static (held, _) => (
            held.Compilation, held.Declared.Body.Length > 0 ? Binds(held.Compilation, held.Declared.Shells) : []));
        context.RegisterSourceOutput(
            context.SyntaxProvider.CreateSyntaxProvider(
                    static (node, _) => node is ClassDeclarationSyntax { BaseList: not null, Parent: BaseNamespaceDeclarationSyntax or CompilationUnitSyntax },
                    static (syntax, token) => syntax.SemanticModel.GetDeclaredSymbol(syntax.Node, token) is INamedTypeSymbol { IsGenericType: false } defined
                        && defined.DeclaringSyntaxReferences.Select(reference => reference.GetSyntax(token)).First(static declared => declared is ClassDeclarationSyntax { BaseList: not null }) == syntax.Node
                        ? defined
                        : null)
                .Combine(bodies)
                .Select(static (entered, token) => entered.Left is { } defined
                    && entered.Right.Binds.RemoveAll(bind => !bind.Method.TypeParameters[0].ConstraintTypes.Any(constraint => defined.AllInterfaces.Contains(constraint, SymbolEqualityComparer.Default))) is { IsEmpty: false } entries
                        ? (defined.Name, Source: Entering(entered.Right.Compilation, defined, entries, token))
                        : default)
                .Where(static entered => entered.Source is not null),
            static (output, entered) => output.AddSource($"{entered.Name}.g.cs", entered.Source));
        context.RegisterSourceOutput(
            scope.SelectMany(static (shell, token) => shell.Declared.Body.Length > 0 && shell.Compilation.GetTypeByMetadataName(Entry) is { } entry
                ? [Shells(shell.Compilation, entry, shell.Declared.Body, shell.Declared.Shells, token)]
                : ImmutableArray<string>.Empty),
            static (output, source) => output.AddSource($"{Entry}.g.cs", source));
    }

    private static ImmutableArray<(IMethodSymbol Method, string? Exposed)> Binds(Compilation compilation, ImmutableArray<(string Type, string? Exposed)> shells)
        => [
            .. from shell in shells
               from type in DocumentationCommentId.GetSymbolsForDeclarationId(shell.Type, compilation).OfType<INamedTypeSymbol>()
               from method in type.GetMembers().OfType<IMethodSymbol>()
               where method is { TypeParameters.Length: 1, Parameters.Length: > 0 }
               select (method, shell.Exposed),
        ];

    private static string Entering(Compilation compilation, INamedTypeSymbol defined, ImmutableArray<(IMethodSymbol Method, string? Exposed)> entries, CancellationToken token) {
        (string usings, Func<ISymbol, SymbolDisplayFormat, string> name) = Scope(
            compilation,
            [defined, .. entries.SelectMany(static row => row.Method.Parameters.Select(static parameter => parameter.Type)
                .Concat(Contracts(row.Method.ReturnType, row.Method.ContainingAssembly)).Append(row.Method.ContainingType))],
            [Entry],
            token);
        IEnumerable<string> methods = entries.Select(row => {
            IMethodSymbol method = row.Method;
            (string Type, string Value)? projected = Project(compilation, method.ReturnType, method.ContainingAssembly, "members", name);
            string call = $"{name(method.ContainingType, s_shown)}.{method.Name}<{name(defined, s_shown)}>({string.Join(", ", method.Parameters.Select(static parameter => parameter.Name))})";
            string signature = $"{projected?.Type ?? name(method.ReturnType, s_shown)} {row.Exposed ?? defined.Name}({string.Join(", ", method.Parameters.Select(parameter => name(parameter, s_signature)))})";
            return projected is { } shape
                ? $"    public static {signature} {{ var members = {call}; return {shape.Value}; }}"
                : $"    public static {signature} => {call};";
        });
        return $$"""
            // <auto-generated/>
            #nullable enable
            {{usings}}
            public static partial class {{Entry}} {
            {{string.Join("\n", methods)}}
            }
            """;
    }

    private static IEnumerable<ITypeSymbol> Contracts(ITypeSymbol type, IAssemblySymbol owner)
        => type is INamedTypeSymbol { IsTupleType: true } tuple
            ? tuple.TupleElements.SelectMany(element => Contracts(element.Type, owner)).Prepend(type)
            : Callbacks(type, owner).SelectMany(Signed).Prepend(type);

    private static IEnumerable<ISymbol> Callbacks(ITypeSymbol type, IAssemblySymbol owner)
        => SymbolEqualityComparer.Default.Equals(type.ContainingAssembly, owner)
           && type is INamedTypeSymbol { TypeKind: TypeKind.Class, IsTupleType: false } body
            ? body.GetMembers().Where(static member => member is IMethodSymbol { MethodKind: MethodKind.Ordinary, DeclaredAccessibility: Accessibility.Public }
                or IPropertySymbol { IsIndexer: false, GetMethod.DeclaredAccessibility: Accessibility.Public })
            : [];

    private static (string Type, string Value)? Project(
        Compilation compilation, ITypeSymbol type, IAssemblySymbol owner, string value, Func<ISymbol, SymbolDisplayFormat, string> name) {
        ImmutableArray<(string Name, string Type, string Value)> members = type switch {
            INamedTypeSymbol { IsTupleType: true } tuple => [
                .. tuple.TupleElements.Select(element => (element, Source: $"{value}.{element.Name}"))
                    .Select(row => (row.element, row.Source, Shape: Project(compilation, row.element.Type, owner, row.Source, name))).ToArray() switch {
                        var projected when projected.Any(static row => row.Shape is not null) => projected.Select(row =>
                            (row.element.Name, row.Shape?.Type ?? name(row.element.Type, s_shown), row.Shape?.Value ?? row.Source)),
                        _ => [],
                    },
            ],
            _ => [.. Callbacks(type, owner).Select(member => (
                member.Name,
                member is IMethodSymbol method ? name(Delegated(compilation, [.. method.Parameters.Select(static parameter => parameter.Type), method.ReturnType]), s_shown) : name(((IPropertySymbol)member).Type, s_shown),
                $"{(member.IsStatic ? name(type, s_shown) : value)}.{member.Name}"))],
        };
        return members.Length > 1
            ? ($"({string.Join(", ", members.Select(static item => $"{item.Type} {item.Name}"))})", $"({string.Join(", ", members.Select(static item => item.Value))})")
            : null;
    }

    private static string Shells(Compilation compilation, INamedTypeSymbol entry, string body, ImmutableArray<(string Type, string? Exposed)> declared, CancellationToken token) {
        ImmutableArray<(IMethodSymbol Method, bool Exposed, INamedTypeSymbol Delegate, string Arguments, ImmutableArray<(ISymbol Member, string Path, ITypeSymbol Type)> Overrides)> shells = [
            .. from method in entry.GetMembers().OfType<IMethodSymbol>()
               where method is { MethodKind: MethodKind.Ordinary, Parameters.Length: > 0 }
               let exposed = declared.Any(row => string.Equals(row.Exposed, method.Name, StringComparison.Ordinal))
               let hosted = Bases(method.Parameters[0].Type).SelectMany(static type => type.GetMembers()).ToLookup(static member => member.Name, StringComparer.OrdinalIgnoreCase)
               select (Method: method, Exposed: exposed,
                   Delegate: Delegated(compilation, exposed ? [method.Parameters[0].Type, method.ReturnType] : [.. method.Parameters.Select(static parameter => parameter.Type), method.ReturnType]),
                   Arguments: exposed ? "" : string.Join(", ", method.Parameters.Skip(1).Select(parameter => Argument(hosted, method, parameter)).Prepend("this")),
                   Overrides: exposed ? [] : Leaves(method.ReturnType, "members", "members").Select(leaf => (Member: Chosen(compilation, hosted[leaf.Name], leaf.Path, leaf.Type), leaf.Path, leaf.Type)).ToImmutableArray()),
        ];
        (INamedTypeSymbol Delegate, INamedTypeSymbol Path, INamedTypeSymbol Assembly, INamedTypeSymbol AssemblyName, INamedTypeSymbol Resolver, INamedTypeSymbol Context) loading = (
            Referenced(compilation, "System.Delegate"), Referenced(compilation, "System.IO.Path"), Referenced(compilation, "System.Reflection.Assembly"), Referenced(compilation, "System.Reflection.AssemblyName"),
            Referenced(compilation, "System.Runtime.Loader.AssemblyDependencyResolver"), Referenced(compilation, "System.Runtime.Loader.AssemblyLoadContext"));
        (string usings, Func<ISymbol, SymbolDisplayFormat, string> name) = Scope(
            compilation,
            [
                loading.Delegate, loading.Path, loading.Assembly, loading.AssemblyName, loading.Resolver, loading.Context,
                .. shells.SelectMany(static shell => shell.Overrides.SelectMany(static row => Signed(row.Member)).Append(shell.Delegate).Append(shell.Method.Parameters[0].Type).Append(shell.Method.ReturnType)),
            ],
            ["Shell", "Context", .. shells.Select(static shell => shell.Method.Name)],
            token);
        return $$"""
            // <auto-generated/>
            #nullable enable
            {{usings}}{{string.Concat(shells.Select(shell => shell.Exposed
                ? $$"""

                    public static class {{shell.Method.Name}} {
                        public static {{name(loading.Delegate, s_shown)}} Attach => Shell.Private<{{name(shell.Delegate, s_shown)}}>(nameof({{Entry}}.{{shell.Method.Name}}));
                    }
                    """
                : $$"""

                    public sealed class {{shell.Method.Name}} : {{name(shell.Method.Parameters[0].Type, s_shown)}} {
                        private readonly {{name(shell.Method.ReturnType, s_shown)}} members;

                        public {{shell.Method.Name}}() => members = Shell.Private<{{name(shell.Delegate, s_shown)}}>(nameof({{Entry}}.{{shell.Method.Name}}))({{shell.Arguments}});
                    {{string.Concat(shell.Overrides.Select(row => $"\n    {Override(compilation, row.Member, row.Path, row.Type, name)}\n"))}}}
                    """))}}

            file static class Shell {
                private static readonly {{name(loading.Assembly, s_shown)}} Loaded = new Context(typeof(Shell).Assembly.Location).LoadFromAssemblyPath({{name(loading.Path, s_shown)}}.Join({{name(loading.Path, s_shown)}}.GetDirectoryName(typeof(Shell).Assembly.Location), {{SymbolDisplay.FormatLiteral(body, quote: true)}}));

                public static T Private<T>(string entry) where T : {{name(loading.Delegate, s_shown)}} => Loaded.GetType(nameof({{Entry}}))!.GetMethod(entry)!.CreateDelegate<T>();
            }

            file sealed class Context(string path) : {{name(loading.Context, s_shown)}}({{name(loading.Path, s_shown)}}.GetFileNameWithoutExtension(path)) {
                private readonly {{name(loading.Resolver, s_shown)}} resolver = new(path);

                protected override {{name(loading.Assembly, s_shown)}}? Load({{name(loading.AssemblyName, s_shown)}} assemblyName) =>
                    resolver.ResolveAssemblyToPath(assemblyName) is { } file ? LoadFromAssemblyPath(file) : GetLoadContext(typeof(Context).Assembly)?.LoadFromAssemblyName(assemblyName);

                protected override nint LoadUnmanagedDll(string unmanagedDllName) =>
                    resolver.ResolveUnmanagedDllToPath(unmanagedDllName) is { } file ? LoadUnmanagedDllFromPath(file) : 0;
            }
            """;
    }

    // --- [NAMES]

    private static (string Usings, Func<ISymbol, SymbolDisplayFormat, string> Name) Scope(Compilation compilation, IEnumerable<ITypeSymbol> read, IEnumerable<string> declared, CancellationToken token) {
        string usings = string.Concat(read.SelectMany(Spaces).Where(static space => !space.IsGlobalNamespace).Select(static space => space.ToDisplayString())
            .Distinct(StringComparer.Ordinal).OrderBy(static space => space, StringComparer.Ordinal).Select(static space => $"using {space};\n"));
        SyntaxTree probe = CSharpSyntaxTree.ParseText(usings + string.Concat(declared.Select(static type => $"class {type} {{ }}\n")), compilation.SyntaxTrees.FirstOrDefault()?.Options as CSharpParseOptions, cancellationToken: token);
        Compilation scoped = compilation.AddSyntaxTrees(probe);
        SemanticModel model = scoped.GetSemanticModel(probe);
        return (usings, (symbol, format) => (symbol is INamedTypeSymbol type && SymbolEqualityComparer.Default.Equals(type.ContainingAssembly, compilation.Assembly) ? scoped.GetTypeByMetadataName(Metadata(type)) ?? symbol : symbol)
            .ToMinimalDisplayString(model, usings.Length, format));
    }

    private static IEnumerable<INamespaceSymbol> Spaces(ITypeSymbol type)
        => type switch {
            IArrayTypeSymbol array => Spaces(array.ElementType),
            IPointerTypeSymbol pointer => Spaces(pointer.PointedAtType),
            INamedTypeSymbol named => [named.ContainingNamespace, .. named.TypeArguments.SelectMany(Spaces), .. named.ContainingType is { } outer ? Spaces(outer) : []],
            _ => [],
        };

    private static string Metadata(INamedTypeSymbol type)
        => type.ContainingType is { } outer ? $"{Metadata(outer)}+{type.MetadataName}"
        : type.ContainingNamespace is { IsGlobalNamespace: false } space ? $"{space.ToDisplayString()}.{type.MetadataName}"
        : type.MetadataName;

    private static IEnumerable<ITypeSymbol> Bases(ITypeSymbol? type) => type is null ? [] : [type, .. Bases(type.BaseType)];

    private static INamedTypeSymbol Referenced(Compilation compilation, string metadata)
        => compilation.GetTypeByMetadataName(metadata) ?? throw new InvalidOperationException($"{metadata} is no type of the shell's references");

    private static INamedTypeSymbol Delegated(Compilation compilation, ImmutableArray<ITypeSymbol> types)
        => types[^1].SpecialType is SpecialType.System_Void
            ? types.Length is 1 ? Referenced(compilation, "System.Action")
            : Referenced(compilation, $"System.Action`{(types.Length - 1).ToString(CultureInfo.InvariantCulture)}").Construct([.. types[..^1]])
            : Referenced(compilation, $"System.Func`{types.Length.ToString(CultureInfo.InvariantCulture)}").Construct([.. types]);

    // --- [OVERRIDES]

    private static IEnumerable<(string Name, string Path, ITypeSymbol Type)> Leaves(ITypeSymbol type, string name, string path)
        => type is INamedTypeSymbol { IsTupleType: true } tuple
            ? tuple.TupleElements.SelectMany(element => Leaves(element.Type, element.Name, $"{path}.{element.Name}"))
            : [(name, path, type)];

    private static string Argument(ILookup<string, ISymbol> hosted, IMethodSymbol method, IParameterSymbol parameter)
        => hosted[parameter.Name].FirstOrDefault() switch {
            IPropertySymbol property => $"() => {property.Name}",
            { } member => member.Name,
            null => throw new InvalidOperationException($"{method.Name} parameter {parameter.Name} names no host member"),
        };

    private static bool Accepts(Compilation compilation, ITypeSymbol supplied, ITypeSymbol wanted)
        => compilation.ClassifyCommonConversion(supplied, wanted) is { IsIdentity: true } or { IsImplicit: true, IsReference: true };

    private static ISymbol Chosen(Compilation compilation, IEnumerable<ISymbol> named, string path, ITypeSymbol type)
        => named.FirstOrDefault(member => member is not IMethodSymbol method
            || ((type as INamedTypeSymbol)?.DelegateInvokeMethod?.Parameters ?? []).All(wanted =>
                method.Parameters.Select(static parameter => parameter.Type).Append(method.ReturnType).Any(supplied => Accepts(compilation, supplied, wanted.Type))))
        ?? throw new InvalidOperationException($"{path} names no host member taking {type.ToDisplayString()}");

    private static IEnumerable<ITypeSymbol> Signed(ISymbol member)
        => member switch {
            IMethodSymbol method => method.Parameters.Select(static parameter => parameter.Type).Append(method.ReturnType),
            IPropertySymbol property => property.Parameters.Select(static parameter => parameter.Type).Append(property.Type),
            IEventSymbol held => [held.Type],
            _ => [],
        };

    private static string Override(Compilation compilation, ISymbol member, string path, ITypeSymbol type, Func<ISymbol, SymbolDisplayFormat, string> name) {
        IMethodSymbol? invoke = (type as INamedTypeSymbol)?.DelegateInvokeMethod;
        ImmutableArray<IParameterSymbol> parameters = member is IMethodSymbol declared ? declared.Parameters : [];
        string inherited = $"base.{name(member, s_called)}";
        string call = invoke is null ? path : $"{path}({string.Join(", ", invoke.Parameters.Aggregate(
            (Next: 0, Passed: ImmutableArray<string>.Empty),
            (held, wanted) => parameters.Skip(held.Next).FirstOrDefault(candidate => Accepts(compilation, candidate.Type, wanted.Type)) is { } matched
                ? (matched.Ordinal + 1, held.Passed.Add(matched.Name))
                : (held.Next, held.Passed.Add(inherited))).Passed)})";
        return $"{(member.DeclaredAccessibility is Accessibility.Public ? "public" : "protected")} override {name(member, s_signature)}" + ((invoke?.ReturnType ?? type) switch {
            { IsTupleType: true } => $" {{ (var returned, {string.Join(", ", parameters.Where(static parameter => parameter.RefKind is RefKind.Ref or RefKind.Out).Select(static parameter => parameter.Name))}) = {call}; return returned; }}",
            var returned when returned.NullableAnnotation is NullableAnnotation.Annotated || returned.OriginalDefinition.SpecialType is SpecialType.System_Nullable_T => $" => {call} ?? {inherited};",
            _ => $" => {call};",
        });
    }
}
