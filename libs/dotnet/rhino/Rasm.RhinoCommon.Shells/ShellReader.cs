using System.Collections.Immutable;
using System.Globalization;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;

namespace Rasm.RhinoCommon.Shells;

// --- [CONTRACT] ------------------------------------------------------------------------

internal sealed record Hosting(string Label, ITypeSymbol Host, bool Exposed, SourceSite Site);

internal sealed record Quota(string Metadata, int Least, int Most) {
    private static readonly Quota s_skin = new("Rhino.Runtime.Skin", Least: 1, Most: 1);

    internal static (ImmutableArray<Quota> Quotas, bool Exclusive) Of(HostOutputKind kind)
        => kind switch {
            HostOutputKind.Skin => ([s_skin], Exclusive: true),
            HostOutputKind.PlugIn => ([s_skin with { Least = 0, Most = 0 }, new("Rhino.PlugIns.PlugIn", Least: 0, Most: 1), new("Grasshopper2.Framework.Plugin", Least: 0, Most: 1)], Exclusive: false),
            _ => ([], Exclusive: false),
        };

    internal bool Holds(Compilation compilation, ITypeSymbol host)
        => compilation.GetTypeByMetadataName(Metadata) is { } role && Spelling.Bases(host).Any(type => SymbolEqualityComparer.Default.Equals(type, role));

    internal static (ImmutableArray<T> Kept, ImmutableArray<ShellFinding> Findings) Checked<T>(
        Compilation compilation, HostOutputKind kind, string subject, ImmutableArray<T> items, Func<T, Hosting> hosting) {
        (ImmutableArray<Quota> quotas, bool exclusive) = Of(kind);
        ImmutableArray<(T Item, Hosting Hosting, Quota? Quota)> rows = [
            .. items.Select(item => (Item: item, Hosting: hosting(item)))
                .Select(row => (row.Item, row.Hosting, row.Hosting.Exposed ? null : quotas.FirstOrDefault(quota => quota.Holds(compilation, row.Hosting.Host)))),
        ];
        ImmutableArray<(Quota Quota, ImmutableArray<Hosting> Held)> counted = [
            .. quotas.Select(quota => (quota, rows.Where(row => quota.Equals(row.Quota)).Select(static row => row.Hosting).ToImmutableArray())),
        ];
        ImmutableHashSet<Quota> exceeded = counted.Where(static count => count.Held.Length > count.Quota.Most).Select(static count => count.Quota).ToImmutableHashSet();
        return (
            [.. rows.Where(row => row.Quota is null ? !exclusive : !exceeded.Contains(row.Quota)).Select(static row => row.Item)],
            [
                .. rows.Where(row => exclusive && row.Quota is null)
                    .Select(row => new ShellFinding.OutputContract(kind, row.Hosting.Label,
                        $"{Roles(quotas)} are the only shells this output emits, not {Spelling.Name(row.Hosting.Host)}", row.Hosting.Site)),
                .. counted.Where(static count => count.Held.Length < count.Quota.Least)
                    .Select(count => new ShellFinding.OutputContract(kind, subject, count.Quota.Counted(count.Held), SourceSite.None)),
                .. counted.Where(static count => count.Held.Length > count.Quota.Most)
                    .SelectMany(count => count.Held.Select(held => new ShellFinding.OutputContract(kind, held.Label, count.Quota.Counted(count.Held), held.Site))),
            ]);
    }

    private string Counted(ImmutableArray<Hosting> held)
        => FormattableString.Invariant($"{Metadata} shells must number {Least} to {Most}, found {held.Length}: {string.Join(", ", held.Select(static row => row.Label).OrderBy(static label => label, StringComparer.Ordinal))}");

    private static string Roles(ImmutableArray<Quota> quotas) => string.Join(", ", quotas.Select(static quota => quota.Metadata));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ShellReader {
    internal const string Entry = "PlugInEntry";
    internal const string Registered = "Registered";

    private sealed record Shell(INamedTypeSymbol Definition, ShellName Name, ImmutableArray<IMethodSymbol> Specific) {
        internal IMethodSymbol Bind => Specific[0].Construct(Definition);

        internal SourceSite Site => SourceSite.Of(Definition);

        internal string Text => Name.For(Definition);

        internal bool Exposed => Name is ShellName.Exposed;

        internal Hosting Hosting => new(Spelling.Name(Definition), Bind.Parameters[0].Type, Exposed, Site);
    }

    private sealed record Family(ITypeSymbol Element, ITypeSymbol Container, string Property, ImmutableArray<(INamedTypeSymbol Type, ImmutableArray<IMethodSymbol> Specific)> Matched) {
        internal string Access => $"{Registered}.{Spelling.Identifier(Property)}";

        internal static ITypeSymbol Holding(Compilation compilation, INamedTypeSymbol? array, ITypeSymbol element)
            => array is null ? compilation.CreateArrayTypeSymbol(element) : array.Construct(element);
    }

    private sealed record Argument(ImmutableArray<string> Declarations, string Value, ImmutableArray<IParameterSymbol> Inputs);

    internal static ShellPlan Plan(Compilation compilation, ShellOptions options, CancellationToken token)
        => options switch {
            { Body.Length: 0, Registrations.Items.IsEmpty: true, Kind: HostOutputKind.None } => ShellPlan.Empty,
            { BodyName.Length: > 0 } when !string.Equals(compilation.AssemblyName, options.BodyName, StringComparison.OrdinalIgnoreCase)
                && compilation.SourceModule.ReferencedAssemblySymbols.FirstOrDefault(assembly => string.Equals(assembly.Identity.Name, options.BodyName, StringComparison.OrdinalIgnoreCase)) is { } body
                => body.GetTypeByMetadataName(Entry) is { } entry ? Hosted(compilation, options, entry, token) : ShellPlan.Empty,
            _ => Bodied(compilation, options, token),
        };

    // --- [BODY]

    private static ShellPlan Bodied(Compilation compilation, ShellOptions options, CancellationToken token) {
        ImmutableArray<ShellRow> rows = options is { Body.Length: 0, Kind: HostOutputKind.None } ? [] : options.Shells.Items;
        ImmutableDictionary<string, ImmutableArray<IMethodSymbol>?> owners = rows.Select(static row => row.TypeId)
            .Concat(options.Registrations.Items)
            .Distinct(StringComparer.Ordinal)
            .ToImmutableDictionary(static id => id, id => Operations(compilation, id), StringComparer.Ordinal);
        ImmutableArray<INamedTypeSymbol> types = owners.IsEmpty ? [] : [
            .. Declared(compilation.Assembly.GlobalNamespace)
                .Where(static type => type is { IsImplicitlyDeclared: false, IsGenericType: false, IsStatic: false, TypeKind: TypeKind.Class or TypeKind.Struct })
                .OrderBy(Spelling.Name, StringComparer.Ordinal)
                .ThenBy(static type => SourceSite.Of(type).SortPath, StringComparer.Ordinal)
                .ThenBy(static type => SourceSite.Of(type).Span.Start),
        ];
        token.ThrowIfCancellationRequested();
        ImmutableArray<Shell> shells = [
            .. from row in rows
               let binds = (owners[row.TypeId] ?? []).Where(static method => !method.Parameters.IsEmpty).ToImmutableArray()
               where !binds.IsEmpty
               from type in types
               let specific = Constraints.MostSpecific(compilation, type, binds)
               where !specific.IsEmpty
               select new Shell(type, row.Name, specific),
        ];
        (ImmutableArray<Shell> kept, ImmutableArray<ShellFinding> contract) = Quota.Checked(
            compilation, options.Kind, compilation.AssemblyName ?? Entry, [.. shells.Where(static shell => shell.Specific.Length is 1)], static shell => shell.Hosting);
        ImmutableArray<Family> families = Families(compilation, options.Registrations.Items.SelectMany(id => owners[id] ?? []), types);
        token.ThrowIfCancellationRequested();
        ImmutableHashSet<INamedTypeSymbol> unreachable = kept.Select(static shell => shell.Definition)
            .Concat(families.SelectMany(static family => family.Matched.Where(static row => row.Specific.Length is 1).Select(static row => row.Type)))
            .Where(type => !Reachable(compilation, type))
            .ToImmutableHashSet<INamedTypeSymbol>(SymbolEqualityComparer.Default);
        ImmutableArray<IGrouping<string, Shell>> named = [
            .. kept.Where(shell => !unreachable.Contains(shell.Definition))
                .GroupBy(static shell => shell.Text, StringComparer.Ordinal)
                .OrderBy(static group => group.Key, StringComparer.Ordinal),
        ];
        ImmutableArray<(BodyEntry? Entry, ImmutableArray<ShellFinding> Findings)> built = [
            .. named.Where(static group => !group.Skip(1).Any()).Select(group => Bound(compilation, options.Kind, group.Single(), families)),
        ];
        ImmutableArray<BodyEntry> entries = [.. built.Select(static row => row.Entry).OfType<BodyEntry>()];
        ImmutableArray<RegistrationSet> sets = [
            .. families.Select(family => new RegistrationSet(
                Spelling.Name(family.Container),
                family.Property,
                [
                    .. family.Matched.Where(row => row.Specific.Length is 1 && !unreachable.Contains(row.Type))
                        .Select(static row => $"{Spelling.Name(row.Specific[0].ContainingType)}.{Spelling.Identifier(row.Specific[0].Name)}<{Spelling.Name(row.Type)}>()")
                        .OrderBy(static call => call, StringComparer.Ordinal),
                ])),
        ];
        return new(
            entries.IsEmpty && sets.IsEmpty ? new ShellOutput.Nothing() : new ShellOutput.Body([.. entries], [.. sets]),
            ShellFinding.Sorted([
                .. owners.Where(static owner => owner.Value is null).Select(static owner => new ShellFinding.MissingType(owner.Key)),
                .. shells.Where(static shell => shell.Specific.Length > 1)
                    .Select(static shell => new ShellFinding.AmbiguousRegistration(Spelling.Name(shell.Definition), Spelling.Listed(shell.Specific), shell.Site)),
                .. families.SelectMany(static family => family.Matched.Where(static row => row.Specific.Length > 1)
                    .Select(static row => new ShellFinding.AmbiguousRegistration(Spelling.Name(row.Type), Spelling.Listed(row.Specific), SourceSite.Of(row.Type)))),
                .. contract,
                .. unreachable.Select(static type => new ShellFinding.UnreachableType(Spelling.Name(type), SourceSite.Of(type))),
                .. named.Where(static group => group.Skip(1).Any())
                    .SelectMany(static group => group.Select(shell => new ShellFinding.DuplicateShell(Spelling.Name(shell.Definition), group.Key, shell.Site))),
                .. built.SelectMany(static row => row.Findings),
            ]));
    }

    private static ImmutableArray<IMethodSymbol>? Operations(Compilation compilation, string id)
        => DocumentationCommentId.GetSymbolsForDeclarationId(id, compilation).OfType<INamedTypeSymbol>().ToImmutableArray() switch {
            { IsEmpty: true } => null,
            var owners => owners.SelectMany(static owner => owner.GetMembers().OfType<IMethodSymbol>())
                .Where(static method => method is { MethodKind: MethodKind.Ordinary, IsStatic: true, DeclaredAccessibility: Accessibility.Public, Arity: 1, ReturnsVoid: false })
                .OrderBy(Spelling.Described, StringComparer.Ordinal)
                .ToImmutableArray(),
        };

    private static IEnumerable<INamedTypeSymbol> Declared(INamespaceSymbol space)
        => space.GetNamespaceMembers().SelectMany(Declared).Concat(space.GetTypeMembers().SelectMany(Nested));

    private static IEnumerable<INamedTypeSymbol> Nested(INamedTypeSymbol type) => type.GetTypeMembers().SelectMany(Nested).Prepend(type);

    private static bool Reachable(Compilation compilation, INamedTypeSymbol type)
        => !type.IsFileLocal && compilation.IsSymbolAccessibleWithin(type, compilation.Assembly) && (type.ContainingType is null || Reachable(compilation, type.ContainingType));

    private static ImmutableArray<Family> Families(Compilation compilation, IEnumerable<IMethodSymbol> operations, ImmutableArray<INamedTypeSymbol> types) {
        ImmutableArray<IGrouping<ITypeSymbol, IMethodSymbol>> grouped = [
            .. operations.Where(static method => method.Parameters.IsEmpty)
                .GroupBy<IMethodSymbol, ITypeSymbol>(static method => method.ReturnType, SymbolEqualityComparer.Default)
                .OrderBy(static group => Spelling.Name(group.Key), StringComparer.Ordinal),
        ];
        ImmutableArray<ImmutableArray<string>> spelled = [.. grouped.Select(static group => Spellings(group.Key))];
        INamedTypeSymbol? array = compilation.GetTypeByMetadataName(typeof(ImmutableArray<>).FullName);
        return [
            .. grouped.Zip(spelled, (group, spellings) => new Family(
                group.Key,
                Family.Holding(compilation, array, group.Key),
                spellings.Select((spelling, level) => (Spelling: spelling, Unique: spelled.Count(other => string.Equals(other[level], spelling, StringComparison.Ordinal)) is 1))
                    .Where(static row => row.Unique)
                    .Select(static row => row.Spelling)
                    .DefaultIfEmpty(spellings[^1])
                    .First(),
                [
                    .. types.Where(static type => !type.IsAbstract)
                        .Select(type => (Type: type, Specific: Constraints.MostSpecific(compilation, type, group)))
                        .Where(static row => !row.Specific.IsEmpty),
                ]))
                .OrderBy(static family => family.Property, StringComparer.Ordinal),
        ];
    }

    private static ImmutableArray<string> Spellings(ITypeSymbol element) {
        ImmutableArray<string> parts = [.. element.ContainingNamespace is { IsGlobalNamespace: false } space ? space.ToDisplayString().Split('.') : [], element.Name];
        return [element.Name, string.Concat(parts), string.Join("_", parts)];
    }

    private static (BodyEntry? Entry, ImmutableArray<ShellFinding> Findings) Bound(Compilation compilation, HostOutputKind kind, Shell shell, ImmutableArray<Family> families) {
        IMethodSymbol bind = shell.Bind;
        ITypeSymbol host = bind.Parameters[0].Type;
        HostSurface surface = HostSurface.Of(compilation, host);
        Boundary boundary = Boundary.Of(compilation, host, bind.ContainingAssembly);
        ImmutableArray<Argument> arguments = [.. bind.Parameters.Skip(1).Select(parameter => Argued(compilation, boundary, parameter, families))];
        ImmutableHashSet<string> taken = arguments.SelectMany(static argument => argument.Inputs)
            .Select(static input => input.Name)
            .Concat(Callback.Projections(bind.ReturnType, boundary, member: null, bind.Name).Select(static callback => callback.Member))
            .Append(bind.Parameters[0].Name)
            .ToImmutableHashSet(StringComparer.Ordinal);
        string local = Spelling.Unique(taken.Contains, "members");
        ImmutableArray<Callback> callbacks = [.. Callback.Projections(bind.ReturnType, boundary, member: null, local)];
        ImmutableArray<ShellFinding> findings = [
            .. SyntaxFacts.IsValidIdentifier(shell.Text) && !string.Equals(shell.Text, Entry, StringComparison.Ordinal)
                ? []
                : ImmutableArray.Create<ShellFinding>(new ShellFinding.OutputContract(kind, shell.Text, $"Shell names are C# identifiers other than {Entry}", shell.Site)),
            .. arguments.SelectMany(static argument => argument.Inputs).SelectMany(input => surface.Refusals(bind.Name, input, surface.Input(input), shell.Site)),
            .. Callback.Collisions(bind.Name, callbacks, shell.Site),
            .. shell.Exposed ? [] : surface.Overrides(bind.Name, callbacks.Where(static callback => callback.Projected), shell.Site).Findings,
        ];
        string receiver = Spelling.Identifier(callbacks is [{ Projected: true } single] ? single.Member : bind.Parameters[0].Name);
        return findings.IsEmpty
            ? (new BodyEntry(
                shell.Text,
                receiver,
                Spelling.Name(host),
                Spelling.Name(bind.ReturnType),
                $"{Spelling.Name(bind.ContainingType)}.{Spelling.Identifier(bind.Name)}<{Spelling.Name(shell.Definition)}>({string.Join(", ", arguments.Select(static argument => argument.Value).Prepend(receiver))})",
                local,
                [.. arguments.SelectMany(static argument => argument.Declarations)],
                callbacks is [{ Projected: false }] ? [] : [.. callbacks.Select(static callback => new Projection(callback.Member, callback.TypeText, callback.Path))]), [])
            : (null, findings);
    }

    private static Argument Argued(Compilation compilation, Boundary boundary, IParameterSymbol parameter, ImmutableArray<Family> families)
        => (families.FirstOrDefault(family => Enumerates(parameter.Type, family.Element)), Constructor(parameter.Type)) switch {
            ({ } family, _) when compilation.ClassifyCommonConversion(family.Container, parameter.Type).IsImplicit => new([], family.Access, []),
            ({ } family, _) => new([], $"[.. {family.Access}]", []),
            (null, { } constructor) => Lowered(boundary, constructor.Parameters, values => $"new {Spelling.Name(parameter.Type)}({values})"),
            _ => Lowered(boundary, [parameter], static values => values),
        };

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

    private static ShellPlan Hosted(Compilation compilation, ShellOptions options, INamedTypeSymbol entry, CancellationToken token) {
        ImmutableHashSet<string> exposed = options.Shells.Items.Select(static row => row.Name).OfType<ShellName.Exposed>().Select(static name => name.Text).ToImmutableHashSet(StringComparer.Ordinal);
        ImmutableArray<(IMethodSymbol Method, ShellFinding? Refusal)> methods = [
            .. entry.GetMembers().OfType<IMethodSymbol>()
                .Where(static method => method is { IsStatic: true, MethodKind: MethodKind.Ordinary, DeclaredAccessibility: Accessibility.Public })
                .GroupBy(static method => method.Name, StringComparer.Ordinal)
                .OrderBy(static group => group.Key, StringComparer.Ordinal)
                .Select(group => (group.First(), Refusal(compilation, options.Kind, group, exposed.Contains(group.Key)))),
        ];
        (ImmutableArray<IMethodSymbol> kept, ImmutableArray<ShellFinding> contract) = Quota.Checked(
            compilation, options.Kind, Entry, [.. methods.Where(static row => row.Refusal is null).Select(static row => row.Method)],
            method => new Hosting(method.Name, method.Parameters[0].Type, exposed.Contains(method.Name), SourceSite.None));
        token.ThrowIfCancellationRequested();
        ImmutableArray<(HostExport? Export, ImmutableArray<ShellFinding> Findings)> built = [
            .. kept.Select(method => Export(compilation, method, exposed.Contains(method.Name))),
        ];
        ImmutableArray<HostExport> exports = [.. built.Select(static row => row.Export).OfType<HostExport>()];
        ImmutableArray<HostSurface> surfaces = [.. kept.Select(method => HostSurface.Of(compilation, method.Parameters[0].Type))];
        AssemblyIdentity identity = entry.ContainingAssembly.Identity;
        ImmutableArray<ShellFinding> findings = [
            .. methods.Select(static row => row.Refusal).OfType<ShellFinding>(),
            .. contract,
            .. built.SelectMany(static row => row.Findings),
        ];
        return new(
            exports.IsEmpty
                ? new ShellOutput.Nothing()
                : new ShellOutput.Host(
                    new HostIdentity(
                        options.Body,
                        identity.Name,
                        identity.Version.Equals(new Version(0, 0, 0, 0)) ? "" : identity.Version.ToString(),
                        string.Concat(identity.PublicKeyToken.Select(static value => value.ToString("X2", CultureInfo.InvariantCulture))),
                        [
                            .. kept.SelectMany(method => Boundary.HostAssemblies(compilation, method.Parameters[0].Type)
                                    .Concat(method.Parameters.SelectMany(static parameter => Assemblies(parameter.Type)))
                                    .Concat(Assemblies(method.ReturnType)))
                                .Where(name => !string.Equals(name, identity.Name, StringComparison.OrdinalIgnoreCase)
                                    && !string.Equals(name, compilation.AssemblyName, StringComparison.OrdinalIgnoreCase))
                                .Distinct(StringComparer.OrdinalIgnoreCase)
                                .OrderBy(static name => name, StringComparer.OrdinalIgnoreCase),
                        ]),
                    Spelling.Unique(name => exports.Any(export => string.Equals(export.ClassName, name, StringComparison.Ordinal)) || surfaces.Any(surface => surface.Taken(name)), "Context"),
                    [.. exports.OrderBy(static export => export.ClassName, StringComparer.Ordinal)]),
            ShellFinding.Sorted(findings));
    }

    private static ShellFinding? Refusal(Compilation compilation, HostOutputKind kind, IGrouping<string, IMethodSymbol> overloads, bool exposed)
        => (overloads.First(), overloads.Skip(1).Any()) switch {
            (_, true) => new ShellFinding.DuplicateShell(Entry, overloads.Key, SourceSite.None),
            (var method, _) => Detail(compilation, method, exposed) is { } detail ? new ShellFinding.OutputContract(kind, Spelling.Described(method), detail, SourceSite.None) : null,
        };

    private static string? Detail(Compilation compilation, IMethodSymbol method, bool exposed)
        => method switch {
            { Arity: > 0 } => "Body entry methods must be closed",
            { Parameters.IsEmpty: true } => "Body entry methods must accept a host as the first parameter",
            { Parameters.Length: > 16 } => "Body entry methods can accept at most sixteen parameters",
            { ReturnsByRef: true } or { ReturnsByRefReadonly: true } => "Body entry methods must return by value",
            _ when method.Parameters.Any(static parameter => parameter.RefKind is not RefKind.None) => "Body entry methods must accept arguments by value",
            _ when method.Parameters.Select(static parameter => parameter.Type).Prepend(method.ReturnType).Any(static type => type is IPointerTypeSymbol or IFunctionPointerTypeSymbol)
                => "Body entry methods must use types representable by System.Func or System.Action",
            _ when exposed => null,
            { ReturnsVoid: true } or { ReturnType.IsRefLikeType: true } => "Hosted body entry methods must return storable callbacks",
            _ => method.Parameters[0].Type switch {
                not INamedTypeSymbol { TypeKind: TypeKind.Class, IsSealed: false, IsStatic: false, IsRecord: false } => $"Host {Spelling.Name(method.Parameters[0].Type)} must be an inheritable class",
                INamedTypeSymbol host when !Public(host) => $"Host {Spelling.Name(host)} must be publicly accessible",
                INamedTypeSymbol host when !host.InstanceConstructors.Any(constructor => HostSurface.Visible(compilation, constructor)
                    && constructor.Parameters.All(static parameter => parameter.IsOptional || parameter.IsParams))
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

    private static (HostExport? Export, ImmutableArray<ShellFinding> Findings) Export(Compilation compilation, IMethodSymbol method, bool exposed)
        => exposed ? (new HostExport.Exposed(Spelling.Identifier(method.Name), method.Name, Spelling.Delegate(method)), []) : Derived(compilation, method);

    private static (HostExport? Export, ImmutableArray<ShellFinding> Findings) Derived(Compilation compilation, IMethodSymbol method) {
        ITypeSymbol host = method.Parameters[0].Type;
        HostSurface surface = HostSurface.Of(compilation, host);
        string className = Spelling.Identifier(method.Name);
        ImmutableArray<(IParameterSymbol Parameter, InputMatch Match, string Mirror)> inputs = [
            .. method.Parameters.Skip(1).Select(parameter => (parameter, surface.Input(parameter), Spelling.Identifier(method.Name + parameter.Name))),
        ];
        Func<string, bool> taken = name => surface.Taken(name)
            || string.Equals(name, method.Name, StringComparison.Ordinal)
            || inputs.Any(input => string.Equals(input.Mirror, name, StringComparison.Ordinal));
        string property = Spelling.Unique(taken, "Shell");
        string field = Spelling.Unique(taken, "_shell");
        ImmutableArray<Callback> leaves = [.. Callback.Leaves(method.ReturnType, method.Parameters[0].Name, property)];
        (ImmutableArray<OverrideMatch.Matched> matched, ImmutableArray<ShellFinding> refused) = surface.Overrides(className, leaves, SourceSite.None);
        ImmutableArray<ShellFinding> findings = [
            .. inputs.SelectMany(input => surface.Refusals(className, input.Parameter, input.Match, SourceSite.None)),
            .. Callback.Collisions(className, leaves, SourceSite.None),
            .. refused,
        ];
        return findings.IsEmpty
            ? (new HostExport.Hosted(
                className,
                method.Name,
                Spelling.Delegate(method),
                Spelling.Name(host),
                Spelling.Name(method.ReturnType),
                property,
                field,
                [
                    .. inputs.Select(static input => (input.Parameter.Type, input.Match, input.Mirror) switch {
                        ({ SpecialType: SpecialType.System_Delegate }, InputMatch.Matched { Member: IMethodSymbol reader }, var mirror)
                            => new Mirror(mirror, Spelling.Name(reader.ReturnType), [.. reader.Parameters.Select(static parameter => parameter.ToDisplayString(Spelling.Signature))]),
                        _ => null,
                    }).OfType<Mirror>(),
                ],
                [
                    "this",
                    .. inputs.Select(static input => (input.Parameter.Type, input.Match) switch {
                        ({ SpecialType: SpecialType.System_Delegate }, InputMatch.Matched { Member: var member }) => $"new {input.Mirror}({Spelling.Identifier(member.Name)})",
                        ({ TypeKind: TypeKind.Delegate }, InputMatch.Matched { Member: IPropertySymbol property }) => $"() => {Spelling.Identifier(property.Name)}",
                        (_, InputMatch.Matched { Member: var member }) => Spelling.Identifier(member.Name),
                        _ => null,
                    }).OfType<string>(),
                ],
                [
                    .. matched.Select(static row => row.Plan)
                        .OrderBy(static plan => plan.Name, StringComparer.Ordinal)
                        .ThenBy(static plan => plan.Signature, StringComparer.Ordinal),
                ]), [])
            : (null, findings);
    }
}
