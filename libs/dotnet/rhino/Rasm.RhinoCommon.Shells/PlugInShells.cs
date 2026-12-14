using System.Collections.Immutable;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;

namespace Rasm.RhinoCommon.Shells;

// --- [COMPOSITION] ---------------------------------------------------------------------

[Generator(LanguageNames.CSharp)]
public sealed class PlugInShells : IIncrementalGenerator {

    // --- [MODELS]

    private readonly struct EquatableArray<T>(ImmutableArray<T> items) : IEquatable<EquatableArray<T>> where T : IEquatable<T> {
        public ImmutableArray<T> Items => items.IsDefault ? [] : items;

        public bool IsEmpty => Items.IsEmpty;

        public bool Equals(EquatableArray<T> other) => Items.AsSpan().SequenceEqual(other.Items.AsSpan());

        public override bool Equals([NotNullWhen(true)] object? obj) => obj is EquatableArray<T> other && Equals(other);

        public override int GetHashCode() => Items.Aggregate(17, static (hash, item) => unchecked(hash * 31 + item.GetHashCode()));
    }

    private readonly record struct ShellSpec(string Type, string? Exposed);

    private readonly record struct ShellOptions(string Body, EquatableArray<ShellSpec> Shells);

    private readonly record struct BindSpec(
        string ContainingType,
        string MethodName,
        string? Exposed,
        string ReturnType,
        string? ProjectedType,
        string? ProjectedValue,
        string ParameterList,
        string ArgumentList,
        EquatableArray<string> Constraints,
        EquatableArray<string> Namespaces);

    private readonly record struct ClassSpec(
        string Name,
        string? Namespace,
        EquatableArray<string> Interfaces);

    // --- [SHELLS]

    private const string Entry = "PlugInEntry";

    private static readonly SymbolDisplayFormat s_shown = SymbolDisplayFormat.MinimallyQualifiedFormat.AddMiscellaneousOptions(SymbolDisplayMiscellaneousOptions.IncludeNullableReferenceTypeModifier);

    private static readonly SymbolDisplayFormat s_qualified = SymbolDisplayFormat.FullyQualifiedFormat
        .WithGlobalNamespaceStyle(SymbolDisplayGlobalNamespaceStyle.Omitted)
        .AddMiscellaneousOptions(SymbolDisplayMiscellaneousOptions.IncludeNullableReferenceTypeModifier);

    private static readonly SymbolDisplayFormat s_signature = s_shown
        .WithKindOptions(SymbolDisplayKindOptions.None)
        .WithMemberOptions(SymbolDisplayMemberOptions.IncludeType | SymbolDisplayMemberOptions.IncludeParameters | SymbolDisplayMemberOptions.IncludeRef)
        .WithParameterOptions(SymbolDisplayParameterOptions.IncludeType | SymbolDisplayParameterOptions.IncludeName | SymbolDisplayParameterOptions.IncludeParamsRefOut);

    private static readonly SymbolDisplayFormat s_qualifiedSignature = s_qualified
        .WithKindOptions(SymbolDisplayKindOptions.None)
        .WithMemberOptions(SymbolDisplayMemberOptions.IncludeType | SymbolDisplayMemberOptions.IncludeParameters | SymbolDisplayMemberOptions.IncludeRef)
        .WithParameterOptions(SymbolDisplayParameterOptions.IncludeType | SymbolDisplayParameterOptions.IncludeName | SymbolDisplayParameterOptions.IncludeParamsRefOut);

    private static readonly SymbolDisplayFormat s_called = s_shown
        .WithKindOptions(SymbolDisplayKindOptions.None)
        .WithMemberOptions(SymbolDisplayMemberOptions.IncludeParameters)
        .WithParameterOptions(SymbolDisplayParameterOptions.IncludeName);

    public void Initialize(IncrementalGeneratorInitializationContext context) {
        IncrementalValueProvider<ShellOptions> options = context.AnalyzerConfigOptionsProvider.Select(static (config, _) => new ShellOptions(
            config.GlobalOptions.TryGetValue("build_property.PlugInBody", out string? body) ? body : "",
            new([
                ..(config.GlobalOptions.TryGetValue("build_property.PlugInShellTypes", out string? types) ? types.Split(['|'], StringSplitOptions.RemoveEmptyEntries) : [])
                    .Select(static row => row.Trim())
                    .Select(static row => row.Split('=') is { Length: 2 } parts ? new ShellSpec(parts[0], parts[1]) : new ShellSpec(row, Exposed: null)),
            ])));

        IncrementalValueProvider<EquatableArray<BindSpec>> binds = context.CompilationProvider
            .Combine(options)
            .Select(static (held, _) => held.Right.Body.Length > 0 ? Binds(held.Left, held.Right.Shells.Items) : default);

        IncrementalValuesProvider<ClassSpec> classes = context.SyntaxProvider.CreateSyntaxProvider(
                static (node, _) => node is ClassDeclarationSyntax { BaseList: not null, Parent: BaseNamespaceDeclarationSyntax or CompilationUnitSyntax },
                static (syntax, token) => syntax.SemanticModel.GetDeclaredSymbol(syntax.Node, token) is INamedTypeSymbol { IsGenericType: false } defined
                    && defined.DeclaringSyntaxReferences.Select(reference => reference.GetSyntax(token)).First(static declared => declared is ClassDeclarationSyntax { BaseList: not null }) == syntax.Node
                    ? new ClassSpec(
                        defined.Name,
                        defined.ContainingNamespace is { IsGlobalNamespace: false } ns ? ns.ToDisplayString() : null,
                        new([.. defined.AllInterfaces.Select(static iface => iface.ToDisplayString(SymbolDisplayFormat.FullyQualifiedFormat))]))
                    : (ClassSpec?)null)
            .Where(static item => item is not null)
            .Select(static (item, _) => item!.Value);

        context.RegisterSourceOutput(
            classes.Combine(binds)
                .Select(static (entered, _) => {
                    ImmutableArray<BindSpec> matching = entered.Right.Items.RemoveAll(bind => !bind.Constraints.Items.Any(constraint => entered.Left.Interfaces.Items.Contains(constraint, StringComparer.Ordinal)));
                    return matching.IsEmpty ? default : (entered.Left.Name, Source: Entering(entered.Left, matching));
                })
                .Where(static entered => entered.Source is not null),
            static (output, entered) => output.AddSource($"{entered.Name}.g.cs", entered.Source));

        context.RegisterSourceOutput(
            context.CompilationProvider
                .Combine(options)
                .SelectMany(static (held, _) => held.Right.Body.Length > 0 && held.Left.GetTypeByMetadataName(Entry) is { } entry
                    ? [Shells(held.Left, entry, held.Right.Body, held.Right.Shells.Items)]
                    : ImmutableArray<string>.Empty),
            static (output, source) => output.AddSource($"{Entry}.g.cs", source));
    }

    private static EquatableArray<BindSpec> Binds(Compilation compilation, ImmutableArray<ShellSpec> shells) {
        ImmutableArray<(IMethodSymbol Method, string? Exposed)> raw = [
            .. from shell in shells
               from type in DocumentationCommentId.GetSymbolsForDeclarationId(shell.Type, compilation).OfType<INamedTypeSymbol>()
               from method in type.GetMembers().OfType<IMethodSymbol>()
               where method is { TypeParameters.Length: 1, Parameters.Length: > 0 }
               select (method, shell.Exposed),
        ];
        if (raw.IsEmpty) return default;
        Func<ISymbol, SymbolDisplayFormat, string> name = Namer(
            compilation,
            raw.SelectMany(static row => row.Method.Parameters.Select(static parameter => parameter.Type)
                .Concat(Contracts(row.Method.ReturnType, row.Method.ContainingAssembly)).Append(row.Method.ContainingType)),
            [Entry]);
        return new([
            .. raw.Select(row => {
                IMethodSymbol method = row.Method;
                (string Type, string Value)? projected = Project(compilation, method.ReturnType, method.ContainingAssembly, "members", name);
                ImmutableArray<string> namespaces = [
                    .. method.Parameters.Select(static parameter => parameter.Type)
                        .Concat(Contracts(method.ReturnType, method.ContainingAssembly))
                        .Append(method.ContainingType)
                        .SelectMany(Spaces)
                        .Where(static space => !space.IsGlobalNamespace)
                        .Select(static space => space.ToDisplayString())
                        .Distinct(StringComparer.Ordinal),
                ];
                return new BindSpec(
                    name(method.ContainingType, s_shown),
                    method.Name,
                    row.Exposed,
                    name(method.ReturnType, s_shown),
                    projected?.Type,
                    projected?.Value,
                    string.Join(", ", method.Parameters.Select(parameter => name(parameter, s_signature))),
                    string.Join(", ", method.Parameters.Select(static parameter => parameter.Name)),
                    new([.. method.TypeParameters[0].ConstraintTypes.Select(static constraint => constraint.ToDisplayString(SymbolDisplayFormat.FullyQualifiedFormat))]),
                    new(namespaces));
            }),
        ]);
    }

    private static string Entering(ClassSpec defined, ImmutableArray<BindSpec> entries) {
        string usings = string.Concat(
            entries.SelectMany(static row => row.Namespaces.Items)
                .Concat(defined.Namespace is { } ns ? [ns] : [])
                .Distinct(StringComparer.Ordinal)
                .OrderBy(static space => space, StringComparer.Ordinal)
                .Select(static space => $"using {space};\n"));
        string definedRef = string.Equals(defined.Name, Entry, StringComparison.Ordinal) && defined.Namespace is { } space
            ? $"{space}.{defined.Name}"
            : defined.Name;
        IEnumerable<string> methods = entries.Select(row => {
            string call = $"{row.ContainingType}.{row.MethodName}<{definedRef}>({row.ArgumentList})";
            string signature = $"{row.ProjectedType ?? row.ReturnType} {row.Exposed ?? defined.Name}({row.ParameterList})";
            return row.ProjectedValue is { } value
                ? $"    public static {signature} {{ var members = {call}; return {value}; }}"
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

    private static string Shells(Compilation compilation, INamedTypeSymbol entry, string body, ImmutableArray<ShellSpec> declared) {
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
        ImmutableArray<ITypeSymbol> read = [
            loading.Delegate, loading.Path, loading.Assembly, loading.AssemblyName, loading.Resolver, loading.Context,
            .. shells.SelectMany(static shell => shell.Overrides.SelectMany(static row => Signed(row.Member)).Append(shell.Delegate).Append(shell.Method.Parameters[0].Type).Append(shell.Method.ReturnType)),
        ];
        string usings = string.Concat(read.SelectMany(Spaces).Where(static space => !space.IsGlobalNamespace).Select(static space => space.ToDisplayString())
            .Distinct(StringComparer.Ordinal).OrderBy(static space => space, StringComparer.Ordinal).Select(static space => $"using {space};\n"));
        Func<ISymbol, SymbolDisplayFormat, string> name = Namer(compilation, read, ["Shell", "Context", .. shells.Select(static shell => shell.Method.Name)]);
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

    private static Func<ISymbol, SymbolDisplayFormat, string> Namer(Compilation compilation, IEnumerable<ITypeSymbol> read, IEnumerable<string> declared) {
        HashSet<string> declaredNames = new(declared, StringComparer.Ordinal);
        ImmutableArray<INamespaceSymbol> spaces = [
            compilation.GlobalNamespace,
            .. read.SelectMany(Spaces).Where(static space => !space.IsGlobalNamespace).Distinct<INamespaceSymbol>(SymbolEqualityComparer.Default),
        ];
        HashSet<string> ambiguous = new(
            read.SelectMany(NamedTypes)
                .Where(type => type is { SpecialType: SpecialType.None, IsTupleType: false, ContainingType: null }
                    && (declaredNames.Contains(type.Name) || spaces.Sum(space => space.GetTypeMembers(type.Name).Length) > 1))
                .Select(static type => type.Name),
            StringComparer.Ordinal);
        return (symbol, format) => ReferenceEquals(format, s_called) || ambiguous.Count is 0 || !UsesAmbiguous(symbol, ambiguous)
            ? symbol.ToDisplayString(format)
            : symbol.ToDisplayString(ReferenceEquals(format, s_signature) ? s_qualifiedSignature : s_qualified);
    }

    private static IEnumerable<INamedTypeSymbol> NamedTypes(ITypeSymbol type)
        => type switch {
            IArrayTypeSymbol array => NamedTypes(array.ElementType),
            IPointerTypeSymbol pointer => NamedTypes(pointer.PointedAtType),
            INamedTypeSymbol { IsTupleType: true } tuple => tuple.TupleElements.SelectMany(static element => NamedTypes(element.Type)),
            INamedTypeSymbol named => [named, .. named.TypeArguments.SelectMany(NamedTypes), .. named.ContainingType is { } outer ? NamedTypes(outer) : []],
            _ => [],
        };

    private static bool UsesAmbiguous(ISymbol symbol, HashSet<string> ambiguous)
        => symbol switch {
            ITypeSymbol type => NamedTypes(type).Any(named => ambiguous.Contains(named.Name)),
            IParameterSymbol parameter => UsesAmbiguous(parameter.Type, ambiguous),
            _ => Signed(symbol).Any(type => UsesAmbiguous(type, ambiguous)),
        };

    private static IEnumerable<INamespaceSymbol> Spaces(ITypeSymbol type)
        => type switch {
            IArrayTypeSymbol array => Spaces(array.ElementType),
            IPointerTypeSymbol pointer => Spaces(pointer.PointedAtType),
            INamedTypeSymbol named => [named.ContainingNamespace, .. named.TypeArguments.SelectMany(Spaces), .. named.ContainingType is { } outer ? Spaces(outer) : []],
            _ => [],
        };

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
        return $"{(member.DeclaredAccessibility is Accessibility.Public ? "public" : "protected")} override {name(member, s_signature)}" + (invoke?.ReturnType ?? type) switch {
            { IsTupleType: true } => $" {{ (var returned, {string.Join(", ", parameters.Where(static parameter => parameter.RefKind is RefKind.Ref or RefKind.Out).Select(static parameter => parameter.Name))}) = {call}; return returned; }}",
            var returned when returned.NullableAnnotation is NullableAnnotation.Annotated || returned.OriginalDefinition.SpecialType is SpecialType.System_Nullable_T => $" => {call} ?? {inherited};",
            _ => $" => {call};",
        };
    }
}
