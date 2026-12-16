using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;

namespace Rasm.RhinoCommon.Shells;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ShellReader {

    // --- [FORMATS]

    internal const string Entry = "PlugInEntry";

    internal static SymbolDisplayFormat Shown { get; } = SymbolDisplayFormat.MinimallyQualifiedFormat.AddMiscellaneousOptions(SymbolDisplayMiscellaneousOptions.IncludeNullableReferenceTypeModifier);

    internal static SymbolDisplayFormat Qualified { get; } = SymbolDisplayFormat.FullyQualifiedFormat
        .WithGlobalNamespaceStyle(SymbolDisplayGlobalNamespaceStyle.Omitted)
        .AddMiscellaneousOptions(SymbolDisplayMiscellaneousOptions.IncludeNullableReferenceTypeModifier);

    internal static SymbolDisplayFormat Signature { get; } = Shown
        .WithKindOptions(SymbolDisplayKindOptions.None)
        .WithMemberOptions(SymbolDisplayMemberOptions.IncludeType | SymbolDisplayMemberOptions.IncludeParameters | SymbolDisplayMemberOptions.IncludeRef)
        .WithParameterOptions(SymbolDisplayParameterOptions.IncludeType | SymbolDisplayParameterOptions.IncludeName | SymbolDisplayParameterOptions.IncludeParamsRefOut);

    internal static SymbolDisplayFormat QualifiedSignature { get; } = Qualified
        .WithKindOptions(SymbolDisplayKindOptions.None)
        .WithMemberOptions(SymbolDisplayMemberOptions.IncludeType | SymbolDisplayMemberOptions.IncludeParameters | SymbolDisplayMemberOptions.IncludeRef)
        .WithParameterOptions(SymbolDisplayParameterOptions.IncludeType | SymbolDisplayParameterOptions.IncludeName | SymbolDisplayParameterOptions.IncludeParamsRefOut);

    internal static SymbolDisplayFormat Called { get; } = Shown
        .WithKindOptions(SymbolDisplayKindOptions.None)
        .WithMemberOptions(SymbolDisplayMemberOptions.IncludeParameters)
        .WithParameterOptions(SymbolDisplayParameterOptions.IncludeName);

    // --- [OPTIONS]

    internal static ShellOptions Options(AnalyzerConfigOptions global)
        => new(
            global.TryGetValue("build_property.PlugInBody", out string? body) ? body : "",
            new([
                .. (global.TryGetValue("build_property.PlugInShellTypes", out string? types) ? types.Split(['|'], StringSplitOptions.RemoveEmptyEntries) : [])
                    .Select(static row => row.Trim())
                    .Select(static row => row.Split(['='], 2) switch {
                        [var type, var exposed] => new ShellSpec(type, exposed, ""),
                        _ => row.Split(['+'], 2) switch {
                            [var type, var suffix] => new ShellSpec(type, Exposed: null, suffix),
                            _ => new ShellSpec(row, Exposed: null, ""),
                        },
                    }),
            ]));

    // --- [CLASSES]

    internal static ClassSpec? Class(GeneratorSyntaxContext syntax, CancellationToken token)
        => syntax.SemanticModel.GetDeclaredSymbol(syntax.Node, token) is INamedTypeSymbol { IsGenericType: false } defined
           && defined.DeclaringSyntaxReferences.Select(reference => reference.GetSyntax(token)).First(static declared => declared is ClassDeclarationSyntax { BaseList: not null }) == syntax.Node
            ? new ClassSpec(
                defined.Name,
                defined.ContainingNamespace is { IsGlobalNamespace: false } space ? space.ToDisplayString() : null,
                new([.. defined.AllInterfaces.Select(static contract => contract.ToDisplayString(SymbolDisplayFormat.FullyQualifiedFormat))]),
                Place.Of(((ClassDeclarationSyntax)syntax.Node).Identifier.GetLocation()))
            : null;

    // --- [BINDS]

    internal static (EquatableArray<BindSpec> Binds, EquatableArray<Finding> Findings) Binds(Compilation compilation, ImmutableArray<ShellSpec> shells) {
        ImmutableArray<(ShellSpec Shell, ImmutableArray<INamedTypeSymbol> Types)> resolved = [
            .. shells.Select(shell => (shell, DocumentationCommentId.GetSymbolsForDeclarationId(shell.Type, compilation).OfType<INamedTypeSymbol>().ToImmutableArray())),
        ];
        ImmutableArray<(IMethodSymbol Method, ShellSpec Shell)> raw = [
            .. from row in resolved
               from type in row.Types
               from method in type.GetMembers().OfType<IMethodSymbol>()
               where method is { TypeParameters.Length: 1, Parameters.Length: > 0 }
               select (method, row.Shell),
        ];
        Func<ISymbol, SymbolDisplayFormat, string> name = Namer(compilation, raw.SelectMany(row => Read(compilation, row.Method)), [Entry]);
        return (
            new([.. raw.Select(row => Bind(compilation, row.Method, row.Shell, name))]),
            new([.. resolved.Where(static row => row.Types.IsEmpty).Select(static row => Finding.Of("SHELL001", row.Shell.Type))]));
    }

    private static BindSpec Bind(Compilation compilation, IMethodSymbol method, ShellSpec shell, Func<ISymbol, SymbolDisplayFormat, string> name) {
        ILookup<string, ISymbol> hosted = Hosted(method.Parameters[0].Type);
        (string Type, string Value)? projected = Project(compilation, method.ReturnType, method.ContainingAssembly, "members", name);
        ImmutableArray<(string Parameters, string Argument)> passed = [
            .. method.Parameters.Select((parameter, index) => (index, Record(parameter.Type)) switch {
                ( > 0, { } constructor) => (
                    string.Join(", ", constructor.Parameters.Select(member => Mirrored(member.Type, method.ContainingAssembly)
                        ? $"{name(Referenced(compilation, "System.Delegate"), Shown)} {member.Name}"
                        : name(member, Signature))),
                    $"new {name(parameter.Type, Shown)}({string.Join(", ", constructor.Parameters.Select(member => Mirrored(member.Type, method.ContainingAssembly)
                        ? $"{member.Name}.Method.CreateDelegate<{name(member.Type, Shown)}>({member.Name}.Target)"
                        : member.Name))})"),
                _ => (name(parameter, Signature), parameter.Name),
            }),
        ];
        ImmutableArray<string> namespaces = [
            .. Read(compilation, method)
                .SelectMany(Spaces)
                .Where(static space => !space.IsGlobalNamespace)
                .Select(static space => space.ToDisplayString())
                .Distinct(StringComparer.Ordinal),
        ];
        ImmutableArray<Finding> findings = [
            .. method.Parameters.Skip(1).SelectMany(parameter => Record(parameter.Type) is { } constructor ? constructor.Parameters : [parameter])
                .Where(parameter => Hosted(hosted, parameter.Name).IsEmpty)
                .Select(parameter => Finding.Of("SHELL002", method.Name, parameter.Name, method.Parameters[0].Type.Name)),
            .. (shell.Exposed is null ? Leaves(method.ReturnType, method.ContainingAssembly) : [])
                .Where(member => !Hosted(hosted, member).Any(Overridable))
                .Select(member => Finding.Of("SHELL003", method.Name, member, method.Parameters[0].Type.Name)),
        ];
        return new BindSpec(
            name(method.ContainingType, Shown),
            method.Name,
            shell.Exposed,
            shell.Suffix,
            name(method.ReturnType, Shown),
            projected?.Type,
            projected?.Value,
            string.Join(", ", passed.Select(static row => row.Parameters)),
            string.Join(", ", passed.Select(static row => row.Argument)),
            new([.. method.TypeParameters[0].ConstraintTypes.Select(static constraint => constraint.ToDisplayString(SymbolDisplayFormat.FullyQualifiedFormat))]),
            new(namespaces),
            new(findings));
    }

    // --- [RECORDS]

    internal static IMethodSymbol? Record(ITypeSymbol type)
        => type is INamedTypeSymbol { IsRecord: true, TypeKind: TypeKind.Class } record
            ? record.InstanceConstructors
                .Where(constructor => constructor is { DeclaredAccessibility: Accessibility.Public }
                    && !(constructor.Parameters is [var only] && SymbolEqualityComparer.Default.Equals(only.Type, record)))
                .OrderByDescending(static constructor => constructor.Parameters.Length)
                .FirstOrDefault()
            : null;

    private static bool Mirrored(ITypeSymbol type, IAssemblySymbol owner)
        => type is INamedTypeSymbol { TypeKind: TypeKind.Delegate } && SymbolEqualityComparer.Default.Equals(type.ContainingAssembly, owner);

    private static IEnumerable<ITypeSymbol> Read(Compilation compilation, IMethodSymbol method)
        => method.Parameters.SelectMany(parameter => Record(parameter.Type) is { } constructor
                ? constructor.Parameters.Select(static member => member.Type).Append(parameter.Type).Append(Referenced(compilation, "System.Delegate"))
                : [parameter.Type])
            .Concat(Contracts(method.ReturnType, method.ContainingAssembly))
            .Append(method.ContainingType);

    // --- [HOSTS]

    internal static ILookup<string, ISymbol> Hosted(ITypeSymbol host)
        => Bases(host).SelectMany(static type => type.GetMembers()).ToLookup(static member => member.Name, StringComparer.OrdinalIgnoreCase);

    internal static ImmutableArray<ISymbol> Hosted(ILookup<string, ISymbol> hosted, string name)
        => hosted[name].ToImmutableArray() switch {
            { IsEmpty: true } => [.. hosted[Stem(name)]],
            var found => found,
        };

    internal static bool Overridable(ISymbol member) => member is { IsStatic: false, IsSealed: false } && (member.IsVirtual || member.IsAbstract || member.IsOverride);

    private static string Stem(string name)
        => name.LastIndexOf("By", StringComparison.Ordinal) switch {
            > 0 and var at when at + 2 < name.Length && char.IsUpper(name[at + 2]) => name[..at],
            _ => name,
        };

    private static IEnumerable<ITypeSymbol> Bases(ITypeSymbol? type) => type is null ? [] : [type, .. Bases(type.BaseType)];

    internal static INamedTypeSymbol Referenced(Compilation compilation, string metadata)
        => compilation.GetTypeByMetadataName(metadata) ?? throw new InvalidOperationException($"{metadata} is no type of this compilation's references");

    // --- [CONTRACTS]

    internal static IEnumerable<ITypeSymbol> Contracts(ITypeSymbol type, IAssemblySymbol owner)
        => type is INamedTypeSymbol { IsTupleType: true } tuple
            ? tuple.TupleElements.SelectMany(element => Contracts(element.Type, owner)).Prepend(type)
            : Callbacks(type, owner).SelectMany(Signed).Prepend(type);

    private static IEnumerable<ISymbol> Callbacks(ITypeSymbol type, IAssemblySymbol owner)
        => SymbolEqualityComparer.Default.Equals(type.ContainingAssembly, owner) && type is INamedTypeSymbol { TypeKind: TypeKind.Class, IsTupleType: false } body
            ? body.GetMembers().Where(static member => member is IMethodSymbol { MethodKind: MethodKind.Ordinary, DeclaredAccessibility: Accessibility.Public, IsImplicitlyDeclared: false }
                or IPropertySymbol { IsIndexer: false, GetMethod.DeclaredAccessibility: Accessibility.Public })
            : [];

    private static IEnumerable<string> Leaves(ITypeSymbol type, IAssemblySymbol owner)
        => type is INamedTypeSymbol { IsTupleType: true } tuple
            ? tuple.TupleElements.SelectMany(element => Callbacks(element.Type, owner).Select(static member => member.Name).DefaultIfEmpty(element.Name))
            : Callbacks(type, owner).Select(static member => member.Name);

    internal static (string Type, string Value)? Project(
        Compilation compilation, ITypeSymbol type, IAssemblySymbol owner, string value, Func<ISymbol, SymbolDisplayFormat, string> name) {
        ImmutableArray<(string Name, string Type, string Value)> members = type switch {
            INamedTypeSymbol { IsTupleType: true } tuple => [
                .. tuple.TupleElements.Select(element => (element, Source: $"{value}.{element.Name}"))
                    .Select(row => (row.element, row.Source, Shape: Project(compilation, row.element.Type, owner, row.Source, name))).ToArray() switch {
                        var projected when projected.Any(static row => row.Shape is not null) => projected.Select(row =>
                            (row.element.Name, row.Shape?.Type ?? name(row.element.Type, Shown), row.Shape?.Value ?? row.Source)),
                        _ => [],
                    },
            ],
            _ => [.. Callbacks(type, owner).Select(member => (
                member.Name,
                member is IMethodSymbol method ? name(Delegated(compilation, [.. method.Parameters.Select(static parameter => parameter.Type), method.ReturnType]), Shown) : name(((IPropertySymbol)member).Type, Shown),
                $"{(member.IsStatic ? name(type, Shown) : value)}.{member.Name}"))],
        };
        return members.Length > 1
            ? ($"({string.Join(", ", members.Select(static item => $"{item.Type} {item.Name}"))})", $"({string.Join(", ", members.Select(static item => item.Value))})")
            : null;
    }

    internal static IEnumerable<ITypeSymbol> Signed(ISymbol member)
        => member switch {
            IMethodSymbol method => method.Parameters.Select(static parameter => parameter.Type).Append(method.ReturnType),
            IPropertySymbol property => property.Parameters.Select(static parameter => parameter.Type).Append(property.Type),
            IEventSymbol held => [held.Type],
            _ => [],
        };

    internal static INamedTypeSymbol Delegated(Compilation compilation, ImmutableArray<ITypeSymbol> types)
        => types[^1].SpecialType is SpecialType.System_Void
            ? types.Length is 1 ? Referenced(compilation, "System.Action")
            : Referenced(compilation, $"System.Action`{(types.Length - 1).ToString(System.Globalization.CultureInfo.InvariantCulture)}").Construct([.. types[..^1]])
            : Referenced(compilation, $"System.Func`{types.Length.ToString(System.Globalization.CultureInfo.InvariantCulture)}").Construct([.. types]);

    // --- [NAMES]

    internal static Func<ISymbol, SymbolDisplayFormat, string> Namer(Compilation compilation, IEnumerable<ITypeSymbol> read, IEnumerable<string> declared) {
        HashSet<string> declaredNames = new(declared, StringComparer.Ordinal);
        ImmutableArray<ITypeSymbol> types = [.. read];
        ImmutableArray<INamespaceSymbol> spaces = [
            compilation.GlobalNamespace,
            .. types.SelectMany(Spaces).Where(static space => !space.IsGlobalNamespace).Distinct<INamespaceSymbol>(SymbolEqualityComparer.Default),
        ];
        HashSet<string> ambiguous = new(
            types.SelectMany(NamedTypes)
                .Where(type => type is { SpecialType: SpecialType.None, IsTupleType: false }
                    && (type.ContainingType is not null || declaredNames.Contains(type.Name) || spaces.Sum(space => space.GetTypeMembers(type.Name).Length) > 1))
                .Select(static type => type.Name),
            StringComparer.Ordinal);
        return (symbol, format) => ReferenceEquals(format, Called) || ambiguous.Count is 0 || !UsesAmbiguous(symbol, ambiguous)
            ? symbol.ToDisplayString(format)
            : symbol.ToDisplayString(ReferenceEquals(format, Signature) ? QualifiedSignature : Qualified);
    }

    internal static IEnumerable<INamespaceSymbol> Spaces(ITypeSymbol type)
        => type switch {
            IArrayTypeSymbol array => Spaces(array.ElementType),
            IPointerTypeSymbol pointer => Spaces(pointer.PointedAtType),
            INamedTypeSymbol named => [named.ContainingNamespace, .. named.TypeArguments.SelectMany(Spaces), .. named.ContainingType is { } outer ? Spaces(outer) : []],
            _ => [],
        };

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
}
