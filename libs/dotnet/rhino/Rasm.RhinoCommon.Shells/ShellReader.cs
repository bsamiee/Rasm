using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;

namespace Rasm.RhinoCommon.Shells;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Binding(string Name, IMethodSymbol Method, bool Exposed, Location Site, int Row = 0) {
    internal const string Skin = "Rhino.Runtime.Skin";

    internal ITypeSymbol Host => Method.Parameters[0].Type;
}

internal sealed class ShellReader(Compilation compilation, ShellOptions options, CancellationToken token) {
    private sealed record Match(IMethodSymbol? Method, Diagnostic? Error);
    private sealed record Family(ITypeSymbol Element, ITypeSymbol Collection, string Property, ImmutableArray<Match> Matches) {
        internal string Access => $"{Registered}.{Spelling.Identifier(Property)}";

        internal string Declaration {
            get {
                IEnumerable<string> calls = Matches.Select(static match => match.Method).OfType<IMethodSymbol>().Select(static method => $"{Spelling.Call(method)}()")
                    .OrderBy(static call => call, StringComparer.Ordinal);
                return $"    public static {Spelling.Name(Collection)} {Spelling.Identifier(Property)} {{ get; }} = [{string.Join(", ", calls)}];";
            }
        }
    }

    internal const string Entry = "PlugInEntry";
    private const string Registered = "Registered";

    internal ShellPlan Read()
        => options switch {
            { Body.Length: 0, Registrations.IsEmpty: true, Kind: HostOutputKind.None } => ShellPlan.Empty,
            { BodyName.Length: > 0 } when !string.Equals(compilation.AssemblyName, options.BodyName, StringComparison.OrdinalIgnoreCase)
                && compilation.SourceModule.ReferencedAssemblySymbols.FirstOrDefault(assembly =>
                    string.Equals(assembly.Identity.Name, options.BodyName, StringComparison.OrdinalIgnoreCase)) is { } body
                => body.GetTypeByMetadataName(Entry) is { } entry ? Hosted(entry) : ShellPlan.Empty,
            _ => Body(),
        };

    private (ImmutableArray<Binding> Kept, ImmutableArray<Diagnostic> Errors) Constrained(ImmutableArray<Binding> bindings, string subject) {
        token.ThrowIfCancellationRequested();
        ImmutableArray<(string Name, int Least, int Most)> roles = options.Kind switch {
            HostOutputKind.Skin => [(Binding.Skin, 1, 1)],
            HostOutputKind.PlugIn => [(Binding.Skin, 0, 0), ("Rhino.PlugIns.PlugIn", 0, 1), ("Grasshopper2.Framework.Plugin", 0, 1)],
            _ => [],
        };
        ImmutableArray<(string Name, INamedTypeSymbol? Type)> hosts = [.. roles.Select(role => (role.Name, compilation.GetTypeByMetadataName(role.Name)))];
        ILookup<string?, Binding> offered = bindings.ToLookup(Role, StringComparer.Ordinal);
        ImmutableArray<Binding> leading = bindings.RemoveAll(binding => Role(binding) is { } name
            && roles.Any(role => role.Most is 1 && string.Equals(role.Name, name, StringComparison.Ordinal))
            && offered[name].Any(other => other.Row < binding.Row));
        ILookup<string?, Binding> groups = leading.ToLookup(Role, StringComparer.Ordinal);
        ImmutableArray<(ImmutableArray<Binding> Members, string Detail)> violations = [
            .. from role in roles
               let members = groups[role.Name].ToImmutableArray()
               where members.Length < role.Least || members.Length > role.Most
               let names = string.Join(", ", members.Select(static held => held.Name).OrderBy(static name => name, StringComparer.Ordinal))
               select (members, FormattableString.Invariant($"{role.Name} shells must number {role.Least} to {role.Most}, found {members.Length}: {names}")),
        ];
        ImmutableArray<Binding> excluded = options.Kind is HostOutputKind.Skin ? [.. groups[null]] : [];
        return (
            leading.RemoveAll(binding => excluded.Contains(binding) || violations.Any(row => row.Members.Contains(binding))),
            [
                .. excluded.Select(binding => Contract(binding.Site, binding.Name, $"Only {Binding.Skin} shells are allowed, received {Spelling.Name(binding.Host)}")),
                .. violations.SelectMany(row => row.Members.IsEmpty ? [Contract(Location.None, subject, row.Detail)] : row.Members.Select(binding => Contract(binding.Site, binding.Name, row.Detail))),
            ]);

        string? Role(Binding binding) => binding.Exposed ? null : hosts.FirstOrDefault(
            role => role.Type is not null && Spelling.Bases(binding.Host).Any(type => Spelling.Same(type, role.Type))).Name;
    }

    private Diagnostic Contract(Location site, string subject, string detail) => ShellDiagnostics.s_outputContract.At(site, options.Kind.ToString(), subject, detail);

    // --- [BODY]

    private ShellPlan Body() {
        ImmutableArray<ShellRow> rows = options is { Body.Length: 0, Kind: HostOutputKind.None } ? [] : options.Shells;
        ImmutableArray<string> fields = options.Body.Length is 0 ? [] : options.Fields;
        ImmutableDictionary<string, ImmutableArray<INamedTypeSymbol>> owners = rows.Select(static row => row.TypeId).Concat(options.Registrations).Concat(fields)
            .Distinct(StringComparer.Ordinal).ToImmutableDictionary(static id => id,
                id => DocumentationCommentId.GetSymbolsForDeclarationId(id, compilation).OfType<INamedTypeSymbol>().ToImmutableArray(), StringComparer.Ordinal);
        ImmutableArray<INamedTypeSymbol> types = owners.IsEmpty ? [] : [
            .. compilation.GetSymbolsWithName(static _ => true, SymbolFilter.Type, token).OfType<INamedTypeSymbol>()
                .Where(static type => type is { IsImplicitlyDeclared: false, IsGenericType: false, TypeKind: TypeKind.Class or TypeKind.Struct or TypeKind.Interface })
                .OrderBy(Spelling.Name, StringComparer.Ordinal),
        ];
        ImmutableArray<INamedTypeSymbol> candidates = [.. types.Where(static type => type is { IsStatic: false, TypeKind: not TypeKind.Interface })];
        ImmutableArray<(ShellRow Row, int Position, ImmutableArray<IMethodSymbol> Methods)> binders = [
            .. rows.Select((row, position) => (row, position, Operations(owners[row.TypeId]).RemoveAll(static method => method.Parameters.IsEmpty))),
        ];
        ImmutableArray<(ShellRow Row, int Position, Match Choice)> shells = [
            .. from binder in binders
               from choice in Matches(candidates, binder.Methods)
               select (binder.Row, binder.Position, choice),
        ];
        ImmutableArray<string> undefined = options.Kind is HostOutputKind.PlugIn && shells.All(static shell => shell.Row.Exposed) ? [
            .. binders.Where(static binder => !binder.Row.Exposed).SelectMany(static binder => binder.Methods)
                .SelectMany(static method => method.TypeParameters[0].ConstraintTypes).Select(static constraint => constraint.ToDisplayString(SymbolDisplayFormat.MinimallyQualifiedFormat))
                .Distinct(StringComparer.Ordinal).OrderBy(static name => name, StringComparer.Ordinal),
        ] : [];
        (ImmutableArray<Binding> kept, ImmutableArray<Diagnostic> violations) = Constrained([
            .. from shell in shells
               where shell.Choice.Method is not null
               let method = shell.Choice.Method
               let definition = method.TypeArguments[0]
               select new Binding(shell.Row.Exposed ? shell.Row.Name : definition.Name + shell.Row.Name, method, shell.Row.Exposed, definition.Site(), shell.Position),
        ], compilation.AssemblyName ?? Entry);
        ImmutableArray<Family> families = Families(options.Registrations.SelectMany(id => Operations(owners[id])), candidates);
        ImmutableArray<(string? Code, ImmutableArray<Diagnostic> Errors)> entries = [
            .. kept.GroupBy(static binding => binding.Name, StringComparer.Ordinal).OrderBy(static group => group.Key, StringComparer.Ordinal)
                .Select(group => group.Skip(1).Any()
                    ? (null, [.. group.Select(static binding => binding.Method.TypeArguments[0]).Distinct<ITypeSymbol>(SymbolEqualityComparer.Default)
                        .Select(type => ShellDiagnostics.s_duplicate.At(type.Site(), Spelling.Name(type), group.Key))])
                    : Bound(group.First(), families)),
        ];
        return new([
            .. ShellWriter.Unit(Entry, [.. entries.Select(static entry => entry.Code).OfType<string>(), .. Projections(types, [.. fields.SelectMany(id => owners[id])], kept)]),
            .. ShellWriter.Unit(Registered, [.. families.Select(static family => family.Declaration)]),
        ], [
            .. owners.Where(static owner => owner.Value.IsEmpty).Select(static owner => ShellDiagnostics.s_missingType.At(Location.None, owner.Key)),
            .. shells.Select(static shell => shell.Choice.Error).OfType<Diagnostic>(),
            .. families.SelectMany(static family => family.Matches).Select(static match => match.Error).OfType<Diagnostic>(),
            .. violations,
            .. undefined.IsEmpty ? [] : ImmutableArray.Create(Contract(Location.None, compilation.AssemblyName ?? Entry, $"No type defines a plug-in. Implement one of {string.Join(", ", undefined)}")),
            .. entries.SelectMany(static entry => entry.Errors),
        ]);
    }

    private static ImmutableArray<IMethodSymbol> Operations(ImmutableArray<INamedTypeSymbol> owners)
        => [.. owners.SelectMany(static owner => owner.GetMembers().OfType<IMethodSymbol>())
            .Where(static method => method is { MethodKind: MethodKind.Ordinary, IsStatic: true, DeclaredAccessibility: Accessibility.Public, Arity: 1, ReturnsVoid: false })];

    private static bool CallableWithoutArguments(IMethodSymbol method)
        => method.Parameters.All(static parameter => parameter.IsOptional || parameter.IsParams);

    private IEnumerable<Match> Matches(ImmutableArray<INamedTypeSymbol> types, ImmutableArray<IMethodSymbol> methods)
        => methods.IsEmpty ? [] : types.Select(type => {
            token.ThrowIfCancellationRequested();
            return Constraints.MostSpecific(compilation, type, methods) switch {
                [] => null,
                [var only] when Reachable(type) => new Match(only.Construct(type), Error: null),
                [_] => new Match(Method: null, ShellDiagnostics.s_unreachable.At(type.Site(), Spelling.Name(type))),
                var ties => new Match(Method: null, ShellDiagnostics.s_ambiguousRegistration.At(type.Site(), Spelling.Name(type), Spelling.Listed(ties))),
            };
        }).OfType<Match>();

    private bool Reachable(INamedTypeSymbol type)
        => !type.IsFileLocal && compilation.IsSymbolAccessibleWithin(type, compilation.Assembly) && (type.ContainingType is null || Reachable(type.ContainingType));

    private ImmutableArray<Family> Families(IEnumerable<IMethodSymbol> operations, ImmutableArray<INamedTypeSymbol> candidates) {
        ImmutableArray<IGrouping<ITypeSymbol, IMethodSymbol>> groups = [
            .. operations.Where(CallableWithoutArguments)
                .GroupBy<IMethodSymbol, ITypeSymbol>(static method => method.ReturnType, SymbolEqualityComparer.Default)
                .OrderBy(static group => Spelling.Name(group.Key), StringComparer.Ordinal),
        ];
        ILookup<string, ITypeSymbol> names = groups.ToLookup(static group => group.Key.Name, static group => group.Key, StringComparer.Ordinal);
        ImmutableHashSet<string> reserved = names.Where(static group => !group.Skip(1).Any()).Select(static group => group.Key).Append(Registered).ToImmutableHashSet(StringComparer.Ordinal);
        INamedTypeSymbol? array = compilation.GetTypeByMetadataName(typeof(ImmutableArray<>).FullName);
        ImmutableArray<INamedTypeSymbol> concrete = [.. candidates.Where(static type => !type.IsAbstract)];
        return [.. groups.Aggregate(ImmutableArray<Family>.Empty, (families, group) => {
            ITypeSymbol type = group.Key;
            string property = names[type.Name].Skip(1).Any() || type.Name is Registered or ""
                ? Spelling.Unique(name => reserved.Contains(name) || families.Any(family => string.Equals(family.Property, name, StringComparison.Ordinal)),
                    string.Concat(Spelling.Name(type).Where(SyntaxFacts.IsIdentifierPartCharacter)))
                : type.Name;
            ITypeSymbol collection = array is null ? compilation.CreateArrayTypeSymbol(type) : array.Construct(type);
            return families.Add(new Family(type, collection, property, [.. Matches(concrete, [.. group])]));
        }).OrderBy(static family => family.Property, StringComparer.Ordinal)];
    }

    private IEnumerable<string> Projections(ImmutableArray<INamedTypeSymbol> types, ImmutableArray<INamedTypeSymbol> contracts, ImmutableArray<Binding> bindings)
        => contracts.IsEmpty ? [] : (from type in types
                                     from field in type.GetMembers().OfType<IFieldSymbol>()
                                     where field.IsStatic
                                     let contract = contracts.FirstOrDefault(candidate => Spelling.Accepts(compilation, field.Type, candidate))
                                     where contract is not null
                                     select (Field: field, Contract: contract))
            .Select((held, index) => {
                string name = Spelling.Unique(candidate => bindings.Any(binding => string.Equals(binding.Name, candidate, StringComparison.Ordinal)
                    || string.Equals(binding.Name, $"get_{candidate}", StringComparison.Ordinal)), FormattableString.Invariant($"Field{index}"));
                bool direct = held.Field.CanBeReferencedByName && Reachable(held.Field.ContainingType) && compilation.IsSymbolAccessibleWithin(held.Field, compilation.Assembly);
                return ShellWriter.Projection(held.Field, held.Contract, name, direct);
            });

    // --- [ARGUMENTS]

    private sealed record Argument(ImmutableArray<string> Declarations, string Value, ImmutableArray<IParameterSymbol> Inputs);

    private (string? Code, ImmutableArray<Diagnostic> Errors) Bound(Binding binding, ImmutableArray<Family> families) {
        IMethodSymbol bind = binding.Method;
        HostSurface surface = HostSurface.Of(compilation, binding);
        Boundary boundary = Boundary.Of(compilation, binding.Host, bind.ContainingAssembly);
        ImmutableArray<Argument> arguments = [.. bind.Parameters.Skip(1).Select(parameter => Argued(boundary, parameter, families))];
        ImmutableArray<Callback> callbacks = [.. Callback.Read(bind.ReturnType, boundary: boundary)];
        ImmutableArray<Diagnostic> errors = [
            .. SyntaxFacts.IsValidIdentifier(binding.Name) && binding.Name is not Entry && !(binding.Exposed && binding.Name is "Attach") ? [] :
                ImmutableArray.Create(Contract(binding.Site, binding.Name, $"Shell names must be valid identifiers distinct from {Entry} and any exported Attach member")),
            .. arguments.SelectMany(static argument => argument.Inputs).Select(input => surface.Input(input).Error).OfType<Diagnostic>(),
            .. callbacks.Where(static callback => callback.Unrepresentable is not null).Select(callback => Contract(binding.Site, callback.Source, callback.Unrepresentable!)),
            .. Callback.Collisions(binding.Name, callbacks, binding.Site),
            .. binding.Exposed || callbacks.Any(static callback => callback.Unrepresentable is not null) ? [] : surface.Overrides(callbacks, "").Errors,
        ];
        string receiver = callbacks is [{ Projected: true } single] ? single.Member : bind.Parameters[0].Name;
        string local = Spelling.Unique(name => string.Equals(name, receiver, StringComparison.Ordinal)
            || arguments.SelectMany(static argument => argument.Inputs).Any(input => string.Equals(input.Name, name, StringComparison.Ordinal)), "members");
        return (errors.IsEmpty ? ShellWriter.Entry(binding, Spelling.Identifier(receiver), local, arguments.SelectMany(static argument => argument.Declarations),
            arguments.Select(static argument => argument.Value), callbacks) : null, errors);
    }

    private Argument Argued(Boundary boundary, IParameterSymbol parameter, ImmutableArray<Family> families) {
        Family? registered = families.FirstOrDefault(family => Enumerates(parameter.Type, family.Element));
        return (registered, Constructor(parameter.Type)) switch {
            (Family family, _) when compilation.ClassifyCommonConversion(family.Collection, parameter.Type).IsImplicit => new([], family.Access, []),
            (Family family, _) => new([], $"[.. {family.Access}]", []),
            (null, IMethodSymbol constructor) => Lowered(boundary, constructor.Parameters, values => $"new {Spelling.Name(parameter.Type)}({values})"),
            _ => Lowered(boundary, [parameter], static values => values),
        };
    }

    private static Argument Lowered(Boundary boundary, ImmutableArray<IParameterSymbol> inputs, Func<string, string> value) {
        ImmutableArray<(string Declaration, string Value)> parts = [.. inputs.Select(boundary.Lowered)];
        return new([.. parts.Select(static part => part.Declaration)], value(string.Join(", ", parts.Select(static part => part.Value))), inputs);
    }

    private static bool Enumerates(ITypeSymbol type, ITypeSymbol element)
        => (type is INamedTypeSymbol named && Yields(named, element)) || type.AllInterfaces.Any(face => Yields(face, element));

    private static bool Yields(INamedTypeSymbol face, ITypeSymbol element)
        => face.OriginalDefinition.SpecialType is SpecialType.System_Collections_Generic_IEnumerable_T && Spelling.Same(face.TypeArguments[0], element);

    private static IMethodSymbol? Constructor(ITypeSymbol type)
        => type is INamedTypeSymbol { IsRecord: true } record
            ? record.InstanceConstructors
                .Where(constructor => constructor.DeclaredAccessibility is Accessibility.Public && !(constructor.Parameters is [var only] && Spelling.Same(only.Type, record)))
                .OrderByDescending(static constructor => constructor.Parameters.Length)
                .FirstOrDefault()
            : null;

    // --- [HOST]

    private ShellPlan Hosted(INamedTypeSymbol entry) {
        ImmutableHashSet<string> exposed = options.Shells.Where(static row => row.Exposed).Select(static row => row.Name).ToImmutableHashSet(StringComparer.Ordinal);
        ImmutableArray<(Binding Binding, Diagnostic? Error)> methods = [
            .. from overloads in entry.GetMembers().OfType<IMethodSymbol>()
                   .Where(static method => method is { IsStatic: true, MethodKind: MethodKind.Ordinary, DeclaredAccessibility: Accessibility.Public })
                   .GroupBy(static method => method.Name, StringComparer.Ordinal).OrderBy(static family => family.Key, StringComparer.Ordinal)
               let binding = new Binding(overloads.Key, overloads.First(), exposed.Contains(overloads.Key), Location.None)
               select (binding, overloads.Skip(1).Any()
                   ? ShellDiagnostics.s_duplicate.At(Location.None, Entry, binding.Name)
                   : Detail(compilation, binding.Method, binding.Exposed) is { } detail ? Contract(Location.None, Spelling.Described(binding.Method), detail) : null),
        ];
        (ImmutableArray<Binding> kept, ImmutableArray<Diagnostic> violations) = Constrained(
            [.. methods.Where(static row => row.Error is null).Select(static row => row.Binding)], Entry);
        ImmutableArray<HostSurface> surfaces = [.. kept.Select(binding => HostSurface.Of(compilation, binding))];
        string context = Spelling.Unique(name => surfaces.Any(surface => string.Equals(surface.Binding.Name, name, StringComparison.Ordinal) || surface.Taken(name)), "Context");
        ImmutableArray<(string? Code, ImmutableArray<Diagnostic> Errors)> exports = [.. surfaces.Select(surface => Export(surface, context))];
        ImmutableArray<IMethodSymbol> fields = options.Fields.IsEmpty ? [] : [
            .. entry.GetMembers().OfType<IPropertySymbol>().Select(static property => property.GetMethod).OfType<IMethodSymbol>()
                .Where(getter => getter is { IsStatic: true, DeclaredAccessibility: Accessibility.Public }
                    && getter.ReturnType.GetDocumentationCommentId() is { } id && options.Fields.Contains(id, StringComparer.Ordinal)),
        ];
        AssemblyIdentity identity = entry.ContainingAssembly.Identity;
        IEnumerable<string> shared = kept.SelectMany(binding => Boundary.HostAssemblies(compilation, binding.Host)
                .Concat(binding.Method.Parameters.SelectMany(static parameter => Assemblies(parameter.Type))).Concat(Assemblies(binding.Method.ReturnType)))
            .Concat(fields.SelectMany(static field => Assemblies(field.ReturnType)))
            .Where(name => !string.Equals(name, identity.Name, StringComparison.OrdinalIgnoreCase) && !string.Equals(name, compilation.AssemblyName, StringComparison.OrdinalIgnoreCase))
            .Distinct(StringComparer.OrdinalIgnoreCase).OrderBy(static name => name, StringComparer.OrdinalIgnoreCase);
        return new(ShellWriter.Hosted(options.Body, identity, shared, ObjectiveCAssemblies(), context, [.. exports.Select(static export => export.Code).OfType<string>()], fields), [
            .. methods.Select(static row => row.Error).OfType<Diagnostic>(),
            .. violations,
            .. exports.SelectMany(static row => row.Errors),
        ]);
    }

    private (ImmutableArray<string> Registrations, IEnumerable<string> Dependencies) ObjectiveCAssemblies() {
        HashSet<string> visited = [with(StringComparer.OrdinalIgnoreCase)];
        ImmutableArray<IAssemblySymbol> roots = [.. compilation.SourceModule.ReferencedAssemblySymbols
            .Where(static assembly => assembly.GetAttributes().Any(static attribute =>
                attribute.AttributeClass?.ToDisplayString() is "System.Reflection.AssemblyMetadataAttribute"
                && attribute.ConstructorArguments is [{ Value: "ObjectiveCClasses" }, { Value: "true" }]))];
        return ([.. roots.Select(static root => root.Identity.Name)], roots.SelectMany(Dependencies));

        IEnumerable<string> Dependencies(IAssemblySymbol assembly)
            => visited.Add(assembly.Identity.Name)
                ? assembly.Modules.SelectMany(static module => module.ReferencedAssemblySymbols).SelectMany(Dependencies).Prepend(assembly.Identity.Name)
                : [];
    }

    private static string? Detail(Compilation compilation, IMethodSymbol method, bool exposed)
        => method switch {
            { Arity: > 0 } => "Body entry methods must be closed",
            { Parameters.IsEmpty: true } => "Body entry methods must accept a host as the first parameter",
            { Parameters.Length: > 16 } => "Body entry methods can accept at most sixteen parameters",
            _ when method.ReturnsByRef || method.ReturnsByRefReadonly => "Body entry methods must return by value",
            _ when method.Parameters.Any(static parameter => parameter.RefKind is not RefKind.None) => "Body entry methods must accept arguments by value",
            _ when method.Parameters.Select(static parameter => parameter.Type).Prepend(method.ReturnType).Any(static type => type is IPointerTypeSymbol or IFunctionPointerTypeSymbol)
                => "Body entry methods must use types representable by System.Func or System.Action",
            _ when exposed => null,
            _ when method.ReturnsVoid || method.ReturnType.IsRefLikeType => "Hosted body entry methods must return storable callbacks",
            _ => method.Parameters[0].Type switch {
                not INamedTypeSymbol { TypeKind: TypeKind.Class, IsSealed: false, IsStatic: false, IsRecord: false } => $"Host {Spelling.Name(method.Parameters[0].Type)} must be an inheritable class",
                INamedTypeSymbol host when !Public(host) => $"Host {Spelling.Name(host)} must be publicly accessible",
                INamedTypeSymbol host when !host.InstanceConstructors.Any(constructor => HostSurface.Visible(compilation, constructor) && CallableWithoutArguments(constructor))
                    => $"Host {Spelling.Name(host)} must have an accessible constructor callable without arguments",
                _ => null,
            },
        };

    private static bool Public(INamedTypeSymbol type) => type.DeclaredAccessibility is Accessibility.Public && (type.ContainingType is null || Public(type.ContainingType));

    private static IEnumerable<string> Assemblies(ITypeSymbol? type)
        => type switch {
            IArrayTypeSymbol array => Assemblies(array.ElementType),
            IPointerTypeSymbol pointer => Assemblies(pointer.PointedAtType),
            INamedTypeSymbol { ContainingAssembly: { } assembly } named => named.TypeArguments.SelectMany(Assemblies).Concat(Assemblies(named.ContainingType)).Prepend(assembly.Identity.Name),
            _ => [],
        };

    private static (string? Code, ImmutableArray<Diagnostic> Errors) Export(HostSurface surface, string context) {
        Binding binding = surface.Binding;
        IMethodSymbol method = binding.Method;
        return binding.Exposed ? (ShellWriter.Exposed(method, context), []) : Derived();

        (string? Code, ImmutableArray<Diagnostic> Errors) Derived() {
            ImmutableArray<(IParameterSymbol Parameter, ISymbol? Member, Diagnostic? Error)> inputs = [
                .. from parameter in method.Parameters.Skip(1)
                   let match = surface.Input(parameter)
                   select (parameter, match.Member, match.Error),
            ];
            bool Taken(string name) => surface.Taken(name) || string.Equals(name, binding.Name, StringComparison.Ordinal);
            string property = Spelling.Unique(Taken, "Shell");
            string field = Spelling.Unique(Taken, "_shell");
            ImmutableArray<Callback> leaves = [.. Callback.Read(method.ReturnType, method.Parameters[0].Name)];
            (ImmutableArray<string> overrides, ImmutableArray<Diagnostic> refused) = surface.Overrides(leaves, property);
            ImmutableArray<Diagnostic> errors = [
                .. inputs.Select(static input => input.Error).OfType<Diagnostic>(),
                .. Callback.Collisions(binding.Name, leaves, Location.None),
                .. refused,
            ];
            return (errors.IsEmpty ? ShellWriter.Derived(method, context, property, field, overrides, inputs.Select(input =>
                ShellWriter.Input(input.Parameter, input.Member!, Spelling.Unique(Taken, FormattableString.Invariant($"Reader{input.Parameter.Ordinal}"))))) : null, errors);
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Constraints {
    internal static ImmutableArray<IMethodSymbol> MostSpecific(Compilation compilation, INamedTypeSymbol type, IEnumerable<IMethodSymbol> operations) {
        ImmutableArray<IMethodSymbol> matched = [.. operations.Where(operation => Satisfies(compilation, operation.TypeParameters[0], type))];
        return [
            .. matched
                .Where(held => !matched.Any(other => !SymbolEqualityComparer.Default.Equals(other, held)
                    && Implies(compilation, type, other.TypeParameters[0], held.TypeParameters[0])
                    && !Implies(compilation, type, held.TypeParameters[0], other.TypeParameters[0]))),
        ];
    }

    private static bool Implies(Compilation compilation, INamedTypeSymbol type, ITypeParameterSymbol narrow, ITypeParameterSymbol wide)
        => (wide.AllowsRefLikeType || !narrow.AllowsRefLikeType)
            && (!wide.HasConstructorConstraint || narrow.HasConstructorConstraint || narrow.HasValueTypeConstraint || narrow.HasUnmanagedTypeConstraint)
            && (!wide.HasValueTypeConstraint || narrow.HasValueTypeConstraint || narrow.HasUnmanagedTypeConstraint)
            && (!wide.HasUnmanagedTypeConstraint || narrow.HasUnmanagedTypeConstraint)
            && (!wide.HasNotNullConstraint
                || narrow.HasNotNullConstraint
                || narrow.HasValueTypeConstraint
                || narrow.HasUnmanagedTypeConstraint
                || (narrow.HasReferenceTypeConstraint && narrow.ReferenceTypeConstraintNullableAnnotation is not NullableAnnotation.Annotated))
            && (!wide.HasReferenceTypeConstraint
                || narrow.HasReferenceTypeConstraint
                || narrow.ConstraintTypes.Any(static constraint => constraint is {
                    TypeKind: TypeKind.Class, SpecialType: not (SpecialType.System_Object or SpecialType.System_ValueType or SpecialType.System_Enum),
                }))
            && wide.ConstraintTypes.All(wanted => wanted.SpecialType switch {
                SpecialType.System_Object => true,
                SpecialType.System_ValueType when narrow.HasValueTypeConstraint || narrow.HasUnmanagedTypeConstraint => true,
                _ => narrow.ConstraintTypes.Any(held => Fits(compilation, Substitute(compilation, held, narrow, type), Substitute(compilation, wanted, wide, type))),
            });

    private static bool Satisfies(Compilation compilation, ITypeParameterSymbol parameter, INamedTypeSymbol type)
        => (!type.IsRefLikeType || parameter.AllowsRefLikeType)
            && (!parameter.HasReferenceTypeConstraint || type.IsReferenceType)
            && (!parameter.HasValueTypeConstraint || type is { IsValueType: true, OriginalDefinition.SpecialType: not SpecialType.System_Nullable_T })
            && (!parameter.HasUnmanagedTypeConstraint || type.IsUnmanagedType)
            && (!parameter.HasNotNullConstraint || type.OriginalDefinition.SpecialType is not SpecialType.System_Nullable_T)
            && (!parameter.HasConstructorConstraint || type.IsValueType || (!type.IsAbstract && type.InstanceConstructors.Any(static constructor =>
                constructor is { Parameters.IsEmpty: true, DeclaredAccessibility: Accessibility.Public })))
            && parameter.ConstraintTypes.All(constraint => Fits(compilation, type, Substitute(compilation, constraint, parameter, type)));

    private static bool Fits(Compilation compilation, ITypeSymbol supplied, ITypeSymbol wanted)
        => compilation.ClassifyConversion(supplied, wanted) is { IsIdentity: true } or { IsImplicit: true, IsReference: true } or { IsImplicit: true, IsBoxing: true };

    private static ITypeSymbol Substitute(Compilation compilation, ITypeSymbol type, ITypeParameterSymbol parameter, ITypeSymbol argument) {
        ITypeSymbol Applied(ITypeSymbol symbol)
            => symbol switch {
                ITypeParameterSymbol held when Spelling.Same(held, parameter) => argument,
                INamedTypeSymbol { IsGenericType: true } named => Closed(named),
                IArrayTypeSymbol array => compilation.CreateArrayTypeSymbol(Applied(array.ElementType), array.Rank),
                _ => symbol,
            };

        INamedTypeSymbol Closed(INamedTypeSymbol named) {
            INamedTypeSymbol open = named.ContainingType is { IsGenericType: true } owner
                ? Closed(owner).GetTypeMembers(named.Name, named.Arity).First(member => Spelling.Same(member.OriginalDefinition, named.OriginalDefinition))
                : named.ConstructedFrom;
            return named.Arity is 0 ? open : open.Construct([.. named.TypeArguments.Select(Applied)]);
        }

        return Applied(type);
    }
}
