using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.Diagnostics;

namespace Rasm.RhinoCommon.Shells;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ShellReader {
    internal const string Entry = "PlugInEntry";
    internal const string Registered = "Registered";

    // --- [INPUTS]

    internal static (string Body, string Shells, string Registrations) Options(AnalyzerConfigOptions global)
        => (global.TryGetValue("build_property.PlugInBody", out string? body) ? body : "",
            global.TryGetValue("build_property.PlugInShellTypes", out string? shells) ? shells : "",
            global.TryGetValue("build_property.PlugInRegistrationTypes", out string? registrations) ? registrations : "");

    private static IEnumerable<string> Rows(string value)
        => value.Split(['|'], StringSplitOptions.RemoveEmptyEntries).Select(static row => row.Trim()).Where(static row => row.Length > 0);

    internal static ImmutableArray<ShellOutput> Read(Compilation compilation, (string Body, string Shells, string Registrations) options, CancellationToken token)
        => (from row in Rows(options.Shells)
            let exposed = row.Split(['='], 2)
            let named = exposed.Length is 1 ? row.Split(['+'], 2) : exposed
            select (Type: named[0].Trim(), Exposed: exposed.ElementAtOrDefault(1)?.Trim(), Suffix: exposed.Length is 1 ? named.ElementAtOrDefault(1)?.Trim() ?? "" : ""))
            .ToImmutableArray() switch {
                _ when options is { Body.Length: 0, Registrations.Length: 0 } => [],
                var bindings when options.Body.Length > 0 && compilation.GetTypeByMetadataName(Entry) is { } entry =>
                    ShellWriter.Shells(compilation, entry, options.Body, bindings.Select(static binding => binding.Exposed).OfType<string>().ToImmutableHashSet(StringComparer.Ordinal)),
                [] when options.Registrations.Length is 0 => [],
                var bindings => Body(compilation, options.Body.Length is 0 ? [] : bindings, [.. Rows(options.Registrations).Distinct(StringComparer.Ordinal)], token),
            };

    private static ImmutableArray<ShellOutput> Body(
        Compilation compilation, ImmutableArray<(string Type, string? Exposed, string Suffix)> bindings, ImmutableArray<string> owners, CancellationToken token) {
        ImmutableDictionary<string, ImmutableArray<IMethodSymbol>> methods = bindings.Select(static row => row.Type).Concat(owners)
            .Distinct(StringComparer.Ordinal).ToImmutableDictionary(static name => name, name => DocumentationCommentId.GetSymbolsForDeclarationId(name, compilation)
                .OfType<INamedTypeSymbol>().ToImmutableArray() switch {
                    { IsEmpty: true } => default,
                    var types => types.SelectMany(static type => type.GetMembers().OfType<IMethodSymbol>())
                        .Where(static method
                            => method is { MethodKind: MethodKind.Ordinary, IsStatic: true, DeclaredAccessibility: Accessibility.Public, Arity: 1, ReturnsVoid: false })
                        .ToImmutableArray(),
                }, StringComparer.Ordinal);
        ImmutableArray<INamedTypeSymbol> types = [.. Declared(compilation.Assembly.GlobalNamespace, token)];
        ImmutableArray<(INamedTypeSymbol Definition, IMethodSymbol Bind, string Name, bool Exposed)> entries = [
            .. from binding in bindings
               where !methods[binding.Type].IsDefaultOrEmpty
               from method in methods[binding.Type]
               where !method.Parameters.IsEmpty
               from type in types
               where Satisfies(compilation, method.TypeParameters[0], type)
               select (type, method.Construct(type), binding.Exposed ?? type.Name + binding.Suffix, binding.Exposed is not null),
        ];
        ImmutableArray<IGrouping<ITypeSymbol, IMethodSymbol>> returned = [
            .. owners.Where(owner => !methods[owner].IsDefaultOrEmpty).SelectMany(owner => methods[owner])
                .Where(static method => method.Parameters.IsEmpty)
                .GroupBy<IMethodSymbol, ITypeSymbol>(static method => method.ReturnType, SymbolEqualityComparer.Default),
        ];
        ImmutableArray<(ITypeSymbol Element, string Name, ImmutableArray<(INamedTypeSymbol Type, IMethodSymbol Method)> Calls)> sets = [
            .. returned.Select(group => (group.Key,
                returned.Count(other => string.Equals(other.Key.Name, group.Key.Name, StringComparison.Ordinal)) is 1
                    ? group.Key.Name
                    : string.Concat(group.Key.ContainingNamespace is { IsGlobalNamespace: false } space
                        ? space.ToDisplayString().Split('.').Append(group.Key.Name)
                        : [group.Key.Name]),
                Calls(compilation, types, [.. group], token))),
        ];
        ImmutableHashSet<INamedTypeSymbol> unreachable = entries.Select(static row => row.Definition)
            .Concat(sets.SelectMany(static set => set.Calls.Select(static call => call.Type)))
            .Distinct<INamedTypeSymbol>(SymbolEqualityComparer.Default).Where(type => !Reachable(compilation, type))
            .ToImmutableHashSet<INamedTypeSymbol>(SymbolEqualityComparer.Default);
        return [
            .. ShellWriter.Body(compilation,
                [.. entries.Where(row => !unreachable.Contains(row.Definition))],
                [.. sets.Select(set => (set.Element, set.Name, Calls: set.Calls.Where(row => !unreachable.Contains(row.Type))
                    .Select(static row => $"{ShellWriter.Name(row.Method.ContainingType)}.{ShellWriter.Identifier(row.Method.Name)}<{ShellWriter.Name(row.Type)}>()")
                    .OrderBy(static call => call, StringComparer.Ordinal).ToImmutableArray()))]),
            .. methods.Where(static pair => pair.Value.IsDefault).OrderBy(static pair => pair.Key, StringComparer.Ordinal)
                .Select(static pair => new ShellOutput.Finding.MissingType(pair.Key)),
            .. unreachable.Select(static type => (Name: type.ToDisplayString(), At: type.Locations[0]))
                .OrderBy(static row => row.Name, StringComparer.Ordinal).ThenBy(static row => row.At.GetLineSpan().Path, StringComparer.Ordinal)
                .Select(static row => new ShellOutput.Finding.Unreachable(row.Name).At(row.At)),
        ];
    }

    // --- [DECLARATIONS]

    private static IEnumerable<INamedTypeSymbol> Declared(INamespaceOrTypeSymbol scope, CancellationToken token) {
        token.ThrowIfCancellationRequested();
        return scope.GetMembers().SelectMany(member => member switch {
            INamespaceSymbol space => Declared(space, token),
            INamedTypeSymbol { IsImplicitlyDeclared: false, IsGenericType: false } type when type is { IsStatic: false, TypeKind: TypeKind.Class or TypeKind.Struct }
                => Declared(type, token).Prepend(type),
            INamedTypeSymbol { IsImplicitlyDeclared: false, IsGenericType: false } container => Declared(container, token),
            _ => [],
        });
    }

    private static bool Reachable(Compilation compilation, INamedTypeSymbol type)
        => !type.IsFileLocal && compilation.IsSymbolAccessibleWithin(type, compilation.Assembly)
            && (type.ContainingType is null || Reachable(compilation, type.ContainingType));

    // --- [CONSTRAINTS]

    private static ImmutableArray<(INamedTypeSymbol Type, IMethodSymbol Method)> Calls(
        Compilation compilation, ImmutableArray<INamedTypeSymbol> types, ImmutableArray<IMethodSymbol> operations, CancellationToken token)
        => [
            .. from type in types
               where !type.IsAbstract
               from operation in Specific(compilation, type, operations, token)
               select (type, operation),
        ];

    private static IEnumerable<IMethodSymbol> Specific(Compilation compilation, INamedTypeSymbol type, ImmutableArray<IMethodSymbol> operations, CancellationToken token) {
        token.ThrowIfCancellationRequested();
        ImmutableArray<IMethodSymbol> matched = [.. operations.Where(operation => Satisfies(compilation, operation.TypeParameters[0], type))];
        return matched.Where(held => !matched.Any(other => !SymbolEqualityComparer.Default.Equals(other, held)
            && Implies(other.TypeParameters[0], held.TypeParameters[0]) && !Implies(held.TypeParameters[0], other.TypeParameters[0])));

        bool Implies(ITypeParameterSymbol narrow, ITypeParameterSymbol wide)
            => (!wide.HasConstructorConstraint || narrow.HasConstructorConstraint || narrow.HasValueTypeConstraint)
                && (!wide.HasValueTypeConstraint || narrow.HasValueTypeConstraint)
                && (!wide.HasUnmanagedTypeConstraint || narrow.HasUnmanagedTypeConstraint)
                && (!wide.HasReferenceTypeConstraint || narrow.HasReferenceTypeConstraint || narrow.ConstraintTypes.Any(static constraint => constraint.TypeKind is TypeKind.Class))
                && wide.ConstraintTypes.All(wanted => narrow.ConstraintTypes.Any(held => Fits(compilation,
                    Substitute(compilation, held, narrow, type), Substitute(compilation, wanted, wide, type))));
    }

    private static bool Satisfies(Compilation compilation, ITypeParameterSymbol parameter, INamedTypeSymbol type)
        => (!type.IsRefLikeType || parameter.AllowsRefLikeType)
           && (!parameter.HasReferenceTypeConstraint || type.IsReferenceType)
           && (!parameter.HasValueTypeConstraint || type.IsValueType)
           && (!parameter.HasUnmanagedTypeConstraint || type.IsUnmanagedType)
           && (!parameter.HasConstructorConstraint || type.IsValueType || (!type.IsAbstract && type.InstanceConstructors.Any(static constructor =>
               constructor is { Parameters.IsEmpty: true, DeclaredAccessibility: Accessibility.Public })))
           && parameter.ConstraintTypes.All(constraint => Fits(compilation, type, Substitute(compilation, constraint, parameter, type)));

    private static bool Fits(Compilation compilation, ITypeSymbol supplied, ITypeSymbol wanted)
        => compilation.ClassifyConversion(supplied, wanted) is { IsIdentity: true } or { IsImplicit: true, IsReference: true } or { IsImplicit: true, IsBoxing: true };

    private static ITypeSymbol Substitute(Compilation compilation, ITypeSymbol type, ITypeParameterSymbol parameter, ITypeSymbol argument)
        => type switch {
            ITypeParameterSymbol held when SymbolEqualityComparer.Default.Equals(held, parameter) => argument,
            INamedTypeSymbol { IsGenericType: true } named
                => named.ConstructedFrom.Construct([.. named.TypeArguments.Select(held => Substitute(compilation, held, parameter, argument))]),
            IArrayTypeSymbol array => compilation.CreateArrayTypeSymbol(Substitute(compilation, array.ElementType, parameter, argument), array.Rank),
            _ => type,
        };

    // --- [HOSTS]

    internal static ILookup<string, ISymbol> Hosted(ITypeSymbol host)
        => Bases(host).SelectMany(static type => type.GetMembers())
            .Where(static member => member is IMethodSymbol { MethodKind: MethodKind.Ordinary, Arity: 0 } or IPropertySymbol { IsIndexer: false }
                && member.DeclaredAccessibility is Accessibility.Public or Accessibility.Protected or Accessibility.ProtectedOrInternal)
            .GroupBy(static member => Root(member), SymbolEqualityComparer.Default)
            .Select(static slot => slot.First())
            .ToLookup(static member => member.Name, StringComparer.OrdinalIgnoreCase);

    private static ISymbol Root(ISymbol member)
        => member switch {
            IMethodSymbol { OverriddenMethod: { } method } => Root(method),
            IPropertySymbol { OverriddenProperty: { } property } => Root(property),
            _ => member,
        };

    private static IEnumerable<ITypeSymbol> Bases(ITypeSymbol? type) => type is null ? [] : Bases(type.BaseType).Prepend(type);

    internal static IEnumerable<ISymbol> Candidates(ILookup<string, ISymbol> hosted, string name)
        => !hosted.Contains(name) && name.LastIndexOf("By", StringComparison.Ordinal) is > 0 and var at && at + 2 < name.Length && char.IsUpper(name[at + 2])
            ? hosted[name[..at]]
            : hosted[name];

    internal static IMethodSymbol? Constructor(ITypeSymbol type)
        => type is INamedTypeSymbol { IsRecord: true } record
            ? record.InstanceConstructors.Where(constructor => constructor.DeclaredAccessibility is Accessibility.Public
                    && !(constructor.Parameters is [var only] && SymbolEqualityComparer.Default.Equals(only.Type, record)))
                .OrderByDescending(static constructor => constructor.Parameters.Length).FirstOrDefault()
            : null;
}
