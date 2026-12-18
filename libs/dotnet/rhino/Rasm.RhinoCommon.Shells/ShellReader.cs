using System.Collections.Immutable;
using System.Globalization;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;

namespace Rasm.RhinoCommon.Shells;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ShellReader {
    internal const string Entry = "PlugInEntry";
    internal const string Registered = "Registered";

    private const string SkinMetadataName = "Rhino.Runtime.Skin";
    private const string PlugInMetadataName = "Rhino.PlugIns.PlugIn";
    private const string GrasshopperPluginMetadataName = "Grasshopper2.Framework.Plugin";
    private const string EtoApplicationMetadataName = "Eto.Forms.Application";

    // --- [SPELLING]

    private static readonly SymbolDisplayFormat s_type = SymbolDisplayFormat.FullyQualifiedFormat
        .WithGlobalNamespaceStyle(SymbolDisplayGlobalNamespaceStyle.Omitted)
        .AddMiscellaneousOptions(SymbolDisplayMiscellaneousOptions.IncludeNullableReferenceTypeModifier);

    private static readonly SymbolDisplayFormat s_signature = s_type
        .WithMemberOptions(SymbolDisplayMemberOptions.IncludeType | SymbolDisplayMemberOptions.IncludeParameters | SymbolDisplayMemberOptions.IncludeRef)
        .WithParameterOptions(SymbolDisplayParameterOptions.IncludeType | SymbolDisplayParameterOptions.IncludeName | SymbolDisplayParameterOptions.IncludeParamsRefOut);

    private static readonly SymbolDisplayFormat s_diagnostic = s_signature
        .WithMemberOptions(
            SymbolDisplayMemberOptions.IncludeContainingType
            | SymbolDisplayMemberOptions.IncludeType
            | SymbolDisplayMemberOptions.IncludeParameters
            | SymbolDisplayMemberOptions.IncludeRef)
        .WithGenericsOptions(SymbolDisplayGenericsOptions.IncludeTypeParameters | SymbolDisplayGenericsOptions.IncludeTypeConstraints);

    internal static string Name(ISymbol symbol) => symbol.ToDisplayString(s_type);

    internal static string Identifier(string name) => SyntaxFacts.GetKeywordKind(name) is SyntaxKind.None ? name : $"@{name}";

    private static string DiagnosticSignature(ISymbol symbol) => symbol.ToDisplayString(s_diagnostic);

    private static string MethodDelegateType(IMethodSymbol method)
        => DelegateType(method.Parameters.Select(static parameter => Name(parameter.Type)), method.ReturnsVoid ? null : Name(method.ReturnType));

    private static string DelegateType(IEnumerable<string> inputTypes, string? returnType) {
        ImmutableArray<string> inputs = [.. inputTypes];
        return returnType is null
            ? inputs.IsEmpty ? "System.Action" : $"System.Action<{string.Join(", ", inputs)}>"
            : $"System.Func<{string.Join(", ", inputs.Append(returnType))}>";
    }

    // --- [OPTIONS]

    internal static ShellOptions ReadOptions(AnalyzerConfigOptions global) {
        string body = global.TryGetValue("build_property.PlugInBody", out string? bodyValue) ? bodyValue.Trim() : "";
        string shells = global.TryGetValue("build_property.PlugInShellTypes", out string? shellsValue) ? shellsValue : "";
        string registrations = global.TryGetValue("build_property.PlugInRegistrationTypes", out string? regValue) ? regValue : "";
        HostOutputKind outputKind = global.TryGetValue("build_property.RhinoOutputKind", out string? kindValue)
            ? ParseOutputKind(kindValue.Trim())
            : HostOutputKind.Unspecified;

        ImmutableArray<ShellBindRow> bindRows = [
            .. from row in SplitRows(shells)
               let exposed = row.Split(['='], 2)
               let named = exposed.Length is 1 ? row.Split(['+'], 2) : exposed
               let typeId = named[0].Trim()
               where typeId.Length > 0
               select new ShellBindRow(
                   typeId,
                   exposed.Length > 1 ? exposed[1].Trim() : null,
                   exposed.Length is 1 && named.Length > 1 ? named[1].Trim() : ""),
        ];

        ImmutableArray<string> registrationRows = [
            .. SplitRows(registrations)
                .Distinct(StringComparer.Ordinal)
                .OrderBy(static row => row, StringComparer.Ordinal),
        ];

        return new(body, outputKind, new(bindRows), new(registrationRows));
    }

    private static HostOutputKind ParseOutputKind(string value)
        => value switch {
            _ when string.Equals(value, "PlugIn", StringComparison.OrdinalIgnoreCase) => HostOutputKind.PlugIn,
            _ when string.Equals(value, "Skin", StringComparison.OrdinalIgnoreCase) => HostOutputKind.Skin,
            _ => HostOutputKind.Unspecified,
        };

    private static IEnumerable<string> SplitRows(string value)
        => value.Split(['|'], StringSplitOptions.RemoveEmptyEntries)
            .Select(static row => row.Trim())
            .Where(static row => row.Length > 0);

    // --- [SYNTAX]

    internal static bool IsCandidateDeclaration(SyntaxNode node)
        => node is TypeDeclarationSyntax { TypeParameterList: null } declaration
            and (ClassDeclarationSyntax or StructDeclarationSyntax or RecordDeclarationSyntax)
            && !declaration.Modifiers.Any(SyntaxKind.StaticKeyword)
            && !HasGenericAncestor(declaration.Parent);

    private static bool HasGenericAncestor(SyntaxNode? parent)
        => parent switch {
            null => false,
            TypeDeclarationSyntax { TypeParameterList.Parameters.Count: > 0 } => true,
            _ => HasGenericAncestor(parent.Parent),
        };

    internal static SyntaxCandidate? ReadSyntaxCandidate(GeneratorSyntaxContext context, CancellationToken token)
        => context.Node is TypeDeclarationSyntax declaration
            && context.SemanticModel.GetDeclaredSymbol(declaration, token) is INamedTypeSymbol
                { IsImplicitlyDeclared: false, IsGenericType: false, IsStatic: false, TypeKind: TypeKind.Class or TypeKind.Struct } symbol
            ? new(
                MetadataName(symbol),
                declaration.SyntaxTree.FilePath,
                declaration.Identifier.SpanStart,
                declaration.Identifier.ValueText,
                IsFileLocalOrNested(symbol),
                declaration.BaseList is { Types.Count: > 0 })
            : null;

    internal static EquatableArray<SyntaxCandidate> NormalizeCandidates(ImmutableArray<SyntaxCandidate> collected) {
        IEnumerable<SyntaxCandidate> globalCandidates = collected
            .Where(static candidate => !candidate.IsFileLocal)
            .GroupBy(static candidate => candidate.MetadataName, StringComparer.Ordinal)
            .Select(static group => {
                SyntaxCandidate primary = group
                    .OrderBy(static candidate => candidate.TreePath, StringComparer.Ordinal)
                    .ThenBy(static candidate => candidate.IdentifierStart)
                    .First();
                return primary with { HasBaseList = group.Any(static candidate => candidate.HasBaseList) };
            });

        IEnumerable<SyntaxCandidate> fileLocalCandidates = collected
            .Where(static candidate => candidate.IsFileLocal)
            .GroupBy(static candidate => (candidate.TreePath, candidate.IdentifierStart, candidate.SimpleName))
            .Select(static group => group.First());

        return new([
            .. globalCandidates.Concat(fileLocalCandidates)
                .OrderBy(static candidate => candidate.IsFileLocal)
                .ThenBy(static candidate => candidate.MetadataName, StringComparer.Ordinal)
                .ThenBy(static candidate => candidate.TreePath, StringComparer.Ordinal)
                .ThenBy(static candidate => candidate.IdentifierStart)
                .ThenBy(static candidate => candidate.SimpleName, StringComparer.Ordinal),
        ]);
    }

    private static bool IsFileLocalOrNested(INamedTypeSymbol symbol)
        => symbol.IsFileLocal || (symbol.ContainingType is { } owner && IsFileLocalOrNested(owner));

    private static string MetadataName(INamedTypeSymbol symbol)
        => symbol.ContainingType is { } owner
            ? $"{MetadataName(owner)}+{symbol.MetadataName}"
            : NamespacePrefix(symbol.ContainingNamespace) is { Length: > 0 } space
                ? $"{space}.{symbol.MetadataName}"
                : symbol.MetadataName;

    private static string NamespacePrefix(INamespaceSymbol? space)
        => space is null or { IsGlobalNamespace: true }
            ? ""
            : NamespacePrefix(space.ContainingNamespace) is { Length: > 0 } parent
                ? $"{parent}.{space.MetadataName}"
                : space.MetadataName;

    // --- [PLANNING]

    internal static ShellPlan Plan(
        Compilation compilation,
        ShellOptions options,
        EquatableArray<SyntaxCandidate> candidates,
        CancellationToken token) {
        token.ThrowIfCancellationRequested();
        return options switch {
            { Body.Length: 0, Registrations.IsEmpty: true, OutputKind: HostOutputKind.Unspecified } => ShellPlan.Empty,
            { Body.Length: > 0 } when compilation.GetTypeByMetadataName(Entry) is { } entry => PlanHost(compilation, entry, options, token),
            { Shells.IsEmpty: true, Registrations.IsEmpty: true, OutputKind: HostOutputKind.Unspecified } => ShellPlan.Empty,
            _ => PlanBody(compilation, options, candidates, token),
        };
    }

    private static EquatableArray<ShellFinding> SortFindings(IEnumerable<ShellFinding> findings)
        => new([
            .. findings
                .Distinct()
                .OrderBy(static finding => finding.OrderKey.RuleId, StringComparer.Ordinal)
                .ThenBy(static finding => finding.OrderKey.Path, StringComparer.Ordinal)
                .ThenBy(static finding => finding.OrderKey.Start)
                .ThenBy(static finding => finding.OrderKey.Key, StringComparer.Ordinal),
        ]);

    // --- [BODY]

    private static ShellPlan PlanBody(
        Compilation compilation,
        ShellOptions options,
        EquatableArray<SyntaxCandidate> candidates,
        CancellationToken token) {
        ImmutableArray<ShellBindRow> activeShells = options.Body.Length is 0 && options.OutputKind is HostOutputKind.Unspecified
            ? []
            : options.Shells.Items;
        ImmutableArray<string> owners = options.Registrations.Items;

        ImmutableDictionary<string, ImmutableArray<IMethodSymbol>> resolvedMethods = activeShells.Select(static row => row.TypeId)
            .Concat(owners)
            .Distinct(StringComparer.Ordinal)
            .ToImmutableDictionary(
                static id => id,
                id => DocumentationCommentId.GetSymbolsForDeclarationId(id, compilation)
                    .OfType<INamedTypeSymbol>()
                    .ToImmutableArray() switch {
                        { IsEmpty: true } => default,
                        var found => [
                            .. found.SelectMany(static type => type.GetMembers().OfType<IMethodSymbol>())
                                .Where(static method => method is { MethodKind: MethodKind.Ordinary, IsStatic: true, DeclaredAccessibility: Accessibility.Public, Arity: 1, ReturnsVoid: false })
                                .OrderBy(static method => DiagnosticSignature(method), StringComparer.Ordinal),
                        ],
                    },
                StringComparer.Ordinal);

        ImmutableArray<IMethodSymbol> allMethods = [
            .. resolvedMethods.Values.Where(static list => !list.IsDefault).SelectMany(static list => list),
        ];
        bool requiresExplicitBase = !allMethods.IsEmpty && allMethods.All(static method =>
            method.TypeParameters[0].ConstraintTypes.Any(static constraint =>
                constraint.SpecialType is not (SpecialType.System_Object or SpecialType.System_ValueType)));

        ImmutableArray<INamedTypeSymbol> types = ResolveCandidates(compilation, candidates, requiresExplicitBase, token);

        ImmutableArray<(INamedTypeSymbol Definition, IMethodSymbol Bind, string Name, bool Exposed, SourceSite Site, ShellFinding? Ambiguity)> bindMatches = [
            .. from binding in activeShells
               where !resolvedMethods[binding.TypeId].IsDefaultOrEmpty
               let bindMethods = resolvedMethods[binding.TypeId].Where(static method => !method.Parameters.IsEmpty).ToImmutableArray()
               where !bindMethods.IsEmpty
               from type in types
               let specific = MostSpecific(compilation, type, bindMethods, token)
               where !specific.IsEmpty
               let site = CanonicalSite(type)
               select specific.Length is 1
                   ? (type, specific[0].Construct(type), binding.ExposedName ?? type.Name + binding.Suffix, binding.ExposedName is not null, site, (ShellFinding?)null)
                   : (type, specific[0].Construct(type), binding.ExposedName ?? type.Name + binding.Suffix, binding.ExposedName is not null, site,
                       new ShellFinding.AmbiguousHostMember(
                           type.ToDisplayString(),
                           binding.TypeId,
                           Name(specific[0].Parameters[0].Type),
                           string.Join("; ", specific.Select(DiagnosticSignature)),
                           site)),
        ];

        ImmutableArray<(INamedTypeSymbol Definition, IMethodSymbol Bind, string Name, bool Exposed, SourceSite Site)> unambiguousBinds = [
            .. bindMatches.Where(static match => match.Ambiguity is null)
                .Select(static match => (match.Definition, match.Bind, match.Name, match.Exposed, match.Site)),
        ];

        (ImmutableArray<(INamedTypeSymbol Definition, IMethodSymbol Bind, string Name, bool Exposed, SourceSite Site)> validBinds, ImmutableArray<ShellFinding> contractFindings)
            = ValidateBodyOutputContract(compilation, options.OutputKind, unambiguousBinds);

        ImmutableArray<IGrouping<ITypeSymbol, IMethodSymbol>> returnedFamilies = [
            .. owners.Where(owner => !resolvedMethods[owner].IsDefaultOrEmpty)
                .SelectMany(owner => resolvedMethods[owner])
                .Where(static method => method.Parameters.IsEmpty)
                .GroupBy<IMethodSymbol, ITypeSymbol>(static method => method.ReturnType, SymbolEqualityComparer.Default)
                .OrderBy(static group => Name(group.Key), StringComparer.Ordinal),
        ];

        ImmutableArray<(ITypeSymbol Element, string PropertyName, ImmutableArray<(INamedTypeSymbol Type, IMethodSymbol Method, SourceSite Site)> Calls, ImmutableArray<ShellFinding> Ambiguities)> families = [
            .. returnedFamilies.Select(group => {
                string propertyName = RegistrationPropertyName(group.Key, returnedFamilies);
                ImmutableArray<IMethodSymbol> familyOperations = [.. group];
                ImmutableArray<(INamedTypeSymbol Type, ImmutableArray<IMethodSymbol> Specific, SourceSite Site)> matched = [
                    .. from type in types
                       where !type.IsAbstract
                       let specific = MostSpecific(compilation, type, familyOperations, token)
                       where !specific.IsEmpty
                       select (type, specific, CanonicalSite(type)),
                ];
                return (
                    group.Key,
                    propertyName,
                    matched.Where(static item => item.Specific.Length is 1)
                        .Select(static item => (item.Type, item.Specific[0], item.Site))
                        .ToImmutableArray(),
                    matched.Where(static item => item.Specific.Length > 1)
                        .Select(static item => (ShellFinding)new ShellFinding.AmbiguousRegistration(
                            item.Type.ToDisplayString(),
                            string.Join("; ", item.Specific.Select(DiagnosticSignature)),
                            item.Site))
                        .ToImmutableArray());
            }),
        ];

        ImmutableHashSet<INamedTypeSymbol> unreachable = validBinds.Select(static row => row.Definition)
            .Concat(families.SelectMany(static family => family.Calls.Select(static call => call.Type)))
            .Distinct<INamedTypeSymbol>(SymbolEqualityComparer.Default)
            .Where(type => !Reachable(compilation, type))
            .ToImmutableHashSet<INamedTypeSymbol>(SymbolEqualityComparer.Default);

        ImmutableArray<(BodyEntryPlan? Plan, ImmutableArray<ShellFinding> Findings)> builtEntries = [
            .. from named in validBinds
                   .Where(row => !unreachable.Contains(row.Definition))
                   .GroupBy(static row => row.Name, StringComparer.Ordinal)
                   .OrderBy(static registration => registration.Key, StringComparer.Ordinal)
               let ordered = named.OrderBy(static row => Name(row.Definition), StringComparer.Ordinal).ToImmutableArray()
               let first = ordered[0]
               select ordered.Length > 1
                   ? ((BodyEntryPlan?)null, ImmutableArray.Create<ShellFinding>(new ShellFinding.DuplicateShell(first.Definition.ToDisplayString(), named.Key, first.Site)))
                   : BuildBodyEntry(compilation, first.Definition, first.Bind, named.Key, first.Exposed, first.Site, families),
        ];

        ImmutableArray<BodyEntryPlan> entries = [
            .. builtEntries.Select(static item => item.Plan).OfType<BodyEntryPlan>()
                .OrderBy(static entry => entry.MethodName, StringComparer.Ordinal),
        ];

        ImmutableArray<RegistrationSetPlan> registrationSets = [
            .. families.Select(family => new RegistrationSetPlan(
                    Name(family.Element),
                    family.PropertyName,
                    new([
                        .. family.Calls
                            .Where(row => !unreachable.Contains(row.Type))
                            .Select(static row => $"{Name(row.Method.ContainingType)}.{Identifier(row.Method.Name)}<{Name(row.Type)}>()")
                            .OrderBy(static call => call, StringComparer.Ordinal),
                    ])))
                .OrderBy(static set => set.PropertyName, StringComparer.Ordinal)
                .ThenBy(static set => set.ElementTypeText, StringComparer.Ordinal),
        ];

        ImmutableArray<ShellFinding> findings = [
            .. resolvedMethods.Where(static pair => pair.Value.IsDefault)
                .Select(static pair => (ShellFinding)new ShellFinding.MissingType(pair.Key, SourceSite.None)),
            .. bindMatches.Select(static match => match.Ambiguity).OfType<ShellFinding>(),
            .. contractFindings,
            .. families.SelectMany(static family => family.Ambiguities),
            .. unreachable.Select(static type => (ShellFinding)new ShellFinding.UnreachableType(type.ToDisplayString(), CanonicalSite(type))),
            .. builtEntries.SelectMany(static item => item.Findings),
        ];

        BodyPlan? bodyPlan = entries.IsEmpty && registrationSets.IsEmpty ? null : new(new(entries), new(registrationSets));
        return new(bodyPlan, null, SortFindings(findings));
    }

    private static string RegistrationPropertyName(ITypeSymbol element, ImmutableArray<IGrouping<ITypeSymbol, IMethodSymbol>> families) {
        if (families.Count(other => string.Equals(other.Key.Name, element.Name, StringComparison.Ordinal)) is 1)
            return element.Name;

        string concatenated = ConcatenatedNamespaceName(element, "");
        return families.Count(other => string.Equals(ConcatenatedNamespaceName(other.Key, ""), concatenated, StringComparison.Ordinal)) is 1
            ? concatenated
            : ConcatenatedNamespaceName(element, "_");
    }

    private static string ConcatenatedNamespaceName(ITypeSymbol element, string separator)
        => element.ContainingNamespace is { IsGlobalNamespace: false } space
            ? string.Join(separator, space.ToDisplayString().Split(['.']).Append(element.Name))
            : element.Name;

    private static (ImmutableArray<(INamedTypeSymbol Definition, IMethodSymbol Bind, string Name, bool Exposed, SourceSite Site)> Valid, ImmutableArray<ShellFinding> Findings)
        ValidateBodyOutputContract(
            Compilation compilation,
            HostOutputKind outputKind,
            ImmutableArray<(INamedTypeSymbol Definition, IMethodSymbol Bind, string Name, bool Exposed, SourceSite Site)> binds) {
        if (outputKind is HostOutputKind.Unspecified)
            return (binds, []);

        INamedTypeSymbol? skinBase = compilation.GetTypeByMetadataName(SkinMetadataName);
        INamedTypeSymbol? plugInBase = compilation.GetTypeByMetadataName(PlugInMetadataName);
        INamedTypeSymbol? ghBase = compilation.GetTypeByMetadataName(GrasshopperPluginMetadataName);

        if (outputKind is HostOutputKind.Skin) {
            ImmutableArray<(INamedTypeSymbol Definition, IMethodSymbol Bind, string Name, bool Exposed, SourceSite Site)> skinBinds = [
                .. binds.Where(row => !row.Exposed && DerivesFrom(row.Bind.Parameters[0].Type, skinBase)),
            ];
            ImmutableArray<(INamedTypeSymbol Definition, IMethodSymbol Bind, string Name, bool Exposed, SourceSite Site)> foreignBinds = [
                .. binds.Where(row => row.Exposed || !DerivesFrom(row.Bind.Parameters[0].Type, skinBase)),
            ];
            ImmutableArray<ShellFinding> foreignFindings = [
                .. foreignBinds.Select(row => (ShellFinding)new ShellFinding.OutputContract(
                    nameof(HostOutputKind.Skin),
                    row.Definition.ToDisplayString(),
                    $"Skin output may only emit {SkinMetadataName} shells, not {Name(row.Bind.Parameters[0].Type)}",
                    row.Site)),
            ];
            return skinBinds switch {
                [] => ([], [.. foreignFindings, new ShellFinding.OutputContract(
                    nameof(HostOutputKind.Skin),
                    compilation.AssemblyName ?? Entry,
                    $"Skin output requires exactly one {SkinMetadataName} definition, found none",
                    SourceSite.None)]),
                [var single] => ([single], foreignFindings),
                var multiple => ([], [
                    .. foreignFindings,
                    .. multiple.Select(row => (ShellFinding)new ShellFinding.OutputContract(
                        nameof(HostOutputKind.Skin),
                        row.Definition.ToDisplayString(),
                        $"Skin output requires exactly one {SkinMetadataName} definition, found {multiple.Length.ToString(CultureInfo.InvariantCulture)}: {string.Join(", ", multiple.Select(static item => item.Definition.ToDisplayString()).OrderBy(static name => name, StringComparer.Ordinal))}",
                        row.Site)),
                ]),
            };
        }

        ImmutableArray<(INamedTypeSymbol Definition, IMethodSymbol Bind, string Name, bool Exposed, SourceSite Site)> skinInPlugIn = [
            .. binds.Where(row => !row.Exposed && DerivesFrom(row.Bind.Parameters[0].Type, skinBase)),
        ];
        ImmutableArray<(INamedTypeSymbol Definition, IMethodSymbol Bind, string Name, bool Exposed, SourceSite Site)> plugIns = [
            .. binds.Where(row => !row.Exposed && DerivesFrom(row.Bind.Parameters[0].Type, plugInBase)),
        ];
        ImmutableArray<(INamedTypeSymbol Definition, IMethodSymbol Bind, string Name, bool Exposed, SourceSite Site)> ghPlugIns = [
            .. binds.Where(row => !row.Exposed && DerivesFrom(row.Bind.Parameters[0].Type, ghBase)),
        ];

        ImmutableArray<ShellFinding> plugInFindings = [
            .. skinInPlugIn.Select(row => (ShellFinding)new ShellFinding.OutputContract(
                nameof(HostOutputKind.PlugIn),
                row.Definition.ToDisplayString(),
                $"Plug-in output cannot host {SkinMetadataName}; set RhinoOutputKind to Skin",
                row.Site)),
            .. plugIns.Length > 1
                ? plugIns.Select(row => (ShellFinding)new ShellFinding.OutputContract(
                    nameof(HostOutputKind.PlugIn),
                    row.Definition.ToDisplayString(),
                    $"Plug-in output allows at most one {PlugInMetadataName} definition, found {plugIns.Length.ToString(CultureInfo.InvariantCulture)}: {string.Join(", ", plugIns.Select(static item => item.Definition.ToDisplayString()).OrderBy(static name => name, StringComparer.Ordinal))}",
                    row.Site))
                : [],
            .. ghPlugIns.Length > 1
                ? ghPlugIns.Select(row => (ShellFinding)new ShellFinding.OutputContract(
                    nameof(HostOutputKind.PlugIn),
                    row.Definition.ToDisplayString(),
                    $"Plug-in output allows at most one {GrasshopperPluginMetadataName} definition, found {ghPlugIns.Length.ToString(CultureInfo.InvariantCulture)}: {string.Join(", ", ghPlugIns.Select(static item => item.Definition.ToDisplayString()).OrderBy(static name => name, StringComparer.Ordinal))}",
                    row.Site))
                : [],
        ];

        ImmutableHashSet<INamedTypeSymbol> rejected = skinInPlugIn.Select(static row => row.Definition)
            .Concat(plugIns.Length > 1 ? plugIns.Select(static row => row.Definition) : [])
            .Concat(ghPlugIns.Length > 1 ? ghPlugIns.Select(static row => row.Definition) : [])
            .ToImmutableHashSet<INamedTypeSymbol>(SymbolEqualityComparer.Default);

        return ([.. binds.Where(row => !rejected.Contains(row.Definition))], plugInFindings);
    }

    private static (BodyEntryPlan? Plan, ImmutableArray<ShellFinding> Findings) BuildBodyEntry(
        Compilation compilation,
        INamedTypeSymbol definition,
        IMethodSymbol bind,
        string name,
        bool exposed,
        SourceSite site,
        ImmutableArray<(ITypeSymbol Element, string PropertyName, ImmutableArray<(INamedTypeSymbol Type, IMethodSymbol Method, SourceSite Site)> Calls, ImmutableArray<ShellFinding> Ambiguities)> families) {
        ITypeSymbol host = bind.Parameters[0].Type;
        HostSurface surface = BuildHostSurface(compilation, host);
        ImmutableHashSet<string> hostClosure = CollectHostClosureAssemblies(compilation, host);

        ImmutableArray<(BodyParameterPlan Plan, ImmutableArray<IParameterSymbol> Inputs)> parameterPlans = [
            .. from parameter in bind.Parameters.Skip(1)
               let matchedFamily = families.Where(family => parameter.Type.AllInterfaces.Prepend(parameter.Type)
                       .OfType<INamedTypeSymbol>()
                       .Any(face => face.OriginalDefinition.SpecialType is SpecialType.System_Collections_Generic_IEnumerable_T
                           && SymbolEqualityComparer.Default.Equals(face.TypeArguments[0], family.Element)))
                   .Select(static family => family.PropertyName)
                   .FirstOrDefault()
               let constructor = RecordConstructor(parameter.Type)
               let inputs = constructor?.Parameters ?? [parameter]
               select matchedFamily is not null
                   ? (new BodyParameterPlan(null, $"[.. {Registered}.{Identifier(matchedFamily)}]"), ImmutableArray<IParameterSymbol>.Empty)
                   : BuildParameterBinding(parameter, constructor, inputs, host, bind.ContainingAssembly, hostClosure),
        ];

        ImmutableArray<ShellFinding> inputFindings = [
            .. parameterPlans.SelectMany(static item => item.Inputs)
                .Select(input => MatchInput(compilation, surface, input) switch {
                    InputResolution.Matched => (ShellFinding?)null,
                    InputResolution.Missing => new ShellFinding.MissingInput(bind.Name, input.Name, host.Name, site),
                    InputResolution.Ambiguous ambiguous => new ShellFinding.AmbiguousHostMember(
                        bind.Name,
                        input.Name,
                        host.Name,
                        string.Join("; ", ambiguous.Signatures),
                        site),
                })
                .OfType<ShellFinding>(),
        ];

        ImmutableArray<CallbackSpec> callbacks = [.. ProjectCallbacks(bind.ReturnType, bind.ContainingAssembly, host, hostClosure, member: null, "members")];
        ImmutableArray<ShellFinding> projectionFindings = DetectProjectionCollisions(bind.Name, callbacks, site);
        ImmutableArray<ShellFinding> overrideFindings = exposed
            ? []
            : ValidateOverrides(compilation, surface, bind.Name, host, callbacks.Where(static callback => callback.Projected).ToImmutableArray(), site);

        ImmutableArray<ShellFinding> allFindings = [.. inputFindings, .. projectionFindings, .. overrideFindings];
        if (!allFindings.IsEmpty)
            return (null, allFindings);

        string receiver = Identifier(callbacks is [{ Projected: true } single] ? single.Member : bind.Parameters[0].Name);
        ImmutableArray<string> callArguments = [receiver, .. parameterPlans.Select(static item => item.Plan.ArgumentExpression)];
        string call = $"{Name(bind.ContainingType)}.{Identifier(bind.Name)}<{Name(definition)}>({string.Join(", ", callArguments)})";

        ImmutableArray<BodyProjectionPlan> projections = [
            .. callbacks.Select(static callback => new BodyProjectionPlan(callback.Member, callback.TypeText, callback.Path)),
        ];

        bool singleUnprojected = callbacks is [{ Projected: false }];
        return (new BodyEntryPlan(
            name,
            receiver,
            Name(host),
            Name(bind.ReturnType),
            call,
            new([.. parameterPlans.Select(static item => item.Plan)]),
            new(projections),
            singleUnprojected), []);
    }

    private static (BodyParameterPlan Plan, ImmutableArray<IParameterSymbol> Inputs) BuildParameterBinding(
        IParameterSymbol parameter,
        IMethodSymbol? constructor,
        ImmutableArray<IParameterSymbol> inputs,
        ITypeSymbol host,
        IAssemblySymbol bindAssembly,
        ImmutableHashSet<string> hostClosure) {
        ImmutableArray<(string Declaration, string Value)> parts = [
            .. inputs.Select(input => LowerBoundaryInput(input, host, bindAssembly, hostClosure)),
        ];
        string declaration = string.Join(", ", parts.Select(static part => part.Declaration));
        string argument = constructor is null
            ? parts[0].Value
            : $"new {Name(parameter.Type)}({string.Join(", ", parts.Select(static part => part.Value))})";
        return (new(declaration, argument), inputs);
    }

    private static (string Declaration, string Value) LowerBoundaryInput(
        IParameterSymbol input,
        ITypeSymbol host,
        IAssemblySymbol bindAssembly,
        ImmutableHashSet<string> hostClosure) {
        string id = Identifier(input.Name);
        if (input.Type is not INamedTypeSymbol { TypeKind: TypeKind.Delegate, DelegateInvokeMethod: { } invoke } delegateType)
            return (input.ToDisplayString(s_signature), id);

        if (IsHostBoundaryDelegate(delegateType, host, bindAssembly, hostClosure))
            return (input.ToDisplayString(s_signature), id);

        bool hasRefLikeOrByRef = invoke.Parameters.Any(static parameter => parameter.RefKind is not RefKind.None || parameter.Type.IsRefLikeType)
            || invoke.ReturnType.IsRefLikeType;
        if (!hasRefLikeOrByRef && AllHostOwnedTypes(invoke, host, bindAssembly, hostClosure)) {
            string bclType = MethodDelegateType(invoke);
            return ($"{bclType} {id}", $"new {Name(delegateType)}({id})");
        }

        return ($"System.Delegate {id}", $"{id}.Method.CreateDelegate<{Name(delegateType)}>({id}.Target)");
    }

    private static bool IsHostBoundaryDelegate(
        INamedTypeSymbol delegateType,
        ITypeSymbol host,
        IAssemblySymbol bindAssembly,
        ImmutableHashSet<string> hostClosure) {
        if (IsBclFuncOrAction(delegateType))
            return true;

        bool sameTestAssembly = SymbolEqualityComparer.Default.Equals(host.ContainingAssembly, bindAssembly);
        return sameTestAssembly
            ? !SymbolEqualityComparer.Default.Equals(delegateType.ContainingAssembly, bindAssembly)
            : hostClosure.Contains(delegateType.ContainingAssembly.Identity.Name);
    }

    private static bool IsBclFuncOrAction(INamedTypeSymbol type)
        => type.ContainingNamespace is { Name: "System", ContainingNamespace.IsGlobalNamespace: true }
            && (string.Equals(type.Name, "Action", StringComparison.Ordinal)
                || string.Equals(type.Name, "Func", StringComparison.Ordinal));

    private static bool AllHostOwnedTypes(
        IMethodSymbol invoke,
        ITypeSymbol host,
        IAssemblySymbol bindAssembly,
        ImmutableHashSet<string> hostClosure) {
        bool sameTestAssembly = SymbolEqualityComparer.Default.Equals(host.ContainingAssembly, bindAssembly);
        return invoke.Parameters.All(parameter => IsTypeHostOwned(parameter.Type, bindAssembly, hostClosure, sameTestAssembly))
            && (invoke.ReturnsVoid || IsTypeHostOwned(invoke.ReturnType, bindAssembly, hostClosure, sameTestAssembly));
    }

    private static bool IsTypeHostOwned(ITypeSymbol type, IAssemblySymbol bindAssembly, ImmutableHashSet<string> hostClosure, bool sameTestAssembly)
        => type switch {
            IArrayTypeSymbol array => IsTypeHostOwned(array.ElementType, bindAssembly, hostClosure, sameTestAssembly),
            IPointerTypeSymbol pointer => IsTypeHostOwned(pointer.PointedAtType, bindAssembly, hostClosure, sameTestAssembly),
            INamedTypeSymbol { IsTupleType: true } tuple => tuple.TupleElements.All(element => IsTypeHostOwned(element.Type, bindAssembly, hostClosure, sameTestAssembly)),
            INamedTypeSymbol named => (sameTestAssembly || !SymbolEqualityComparer.Default.Equals(named.ContainingAssembly, bindAssembly))
                && (sameTestAssembly || named.ContainingAssembly is null || hostClosure.Contains(named.ContainingAssembly.Identity.Name))
                && named.TypeArguments.All(argument => IsTypeHostOwned(argument, bindAssembly, hostClosure, sameTestAssembly)),
            _ => true,
        };

    // --- [HOST]

    private static ShellPlan PlanHost(
        Compilation compilation,
        INamedTypeSymbol entry,
        ShellOptions options,
        CancellationToken token) {
        token.ThrowIfCancellationRequested();
        ImmutableHashSet<string> exposedNames = options.Shells.Items
            .Select(static row => row.ExposedName)
            .OfType<string>()
            .ToImmutableHashSet(StringComparer.Ordinal);

        ImmutableArray<IMethodSymbol> entryMethods = [
            .. entry.GetMembers()
                .OfType<IMethodSymbol>()
                .Where(static method => method is { IsStatic: true, MethodKind: MethodKind.Ordinary, Parameters.Length: > 0 })
                .OrderBy(static method => method.Name, StringComparer.Ordinal),
        ];

        (ImmutableArray<IMethodSymbol> validMethods, ImmutableArray<ShellFinding> contractFindings)
            = ValidateHostOutputContract(compilation, options.OutputKind, entryMethods, exposedNames);

        ImmutableArray<(HostExportPlan? Export, ImmutableArray<ShellFinding> Findings)> built = [
            .. validMethods.Select(method => {
                string className = Identifier(method.Name);
                string bindDelegate = MethodDelegateType(method);
                return exposedNames.Contains(method.Name)
                    ? ((HostExportPlan?)new HostExportPlan.Exposed(className, method.Name, bindDelegate), ImmutableArray<ShellFinding>.Empty)
                    : BuildHostedClass(compilation, method, className, bindDelegate);
            }),
        ];

        ImmutableArray<HostExportPlan> exports = [
            .. built.Select(static item => item.Export).OfType<HostExportPlan>()
                .OrderBy(static export => export.ClassName, StringComparer.Ordinal),
        ];

        ImmutableArray<ShellFinding> findings = [
            .. contractFindings,
            .. built.SelectMany(static item => item.Findings),
        ];

        if (exports.IsEmpty)
            return new(null, null, SortFindings(findings));

        AssemblyIdentity identity = entry.ContainingAssembly.Identity;
        string publicKeyToken = identity.HasPublicKey
            ? string.Concat(identity.PublicKeyToken.Select(static value => value.ToString("X2", CultureInfo.InvariantCulture)))
            : "";

        ImmutableArray<string> hostAssemblies = CollectSharedHostAssemblies(compilation, validMethods, entry.ContainingAssembly);
        HostBodyIdentity bodyIdentity = new(
            options.Body,
            identity.Name,
            identity.Version.ToString(),
            publicKeyToken,
            Entry,
            new(hostAssemblies));

        return new(null, new HostPlan(bodyIdentity, new(exports)), SortFindings(findings));
    }

    private static (ImmutableArray<IMethodSymbol> Valid, ImmutableArray<ShellFinding> Findings) ValidateHostOutputContract(
        Compilation compilation,
        HostOutputKind outputKind,
        ImmutableArray<IMethodSymbol> methods,
        ImmutableHashSet<string> exposedNames) {
        if (outputKind is HostOutputKind.Unspecified)
            return (methods, []);

        INamedTypeSymbol? skinBase = compilation.GetTypeByMetadataName(SkinMetadataName);
        INamedTypeSymbol? plugInBase = compilation.GetTypeByMetadataName(PlugInMetadataName);
        INamedTypeSymbol? ghBase = compilation.GetTypeByMetadataName(GrasshopperPluginMetadataName);

        if (outputKind is HostOutputKind.Skin) {
            ImmutableArray<IMethodSymbol> skins = [.. methods.Where(method => !exposedNames.Contains(method.Name) && DerivesFrom(method.Parameters[0].Type, skinBase))];
            ImmutableArray<IMethodSymbol> foreign = [.. methods.Where(method => exposedNames.Contains(method.Name) || !DerivesFrom(method.Parameters[0].Type, skinBase))];
            ImmutableArray<ShellFinding> foreignFindings = [
                .. foreign.Select(method => (ShellFinding)new ShellFinding.OutputContract(
                    nameof(HostOutputKind.Skin),
                    method.Name,
                    $"Skin shell may only emit a concrete {SkinMetadataName} class, not {Name(method.Parameters[0].Type)}",
                    SourceSite.None)),
            ];
            return skins switch {
                [] => ([], [.. foreignFindings, new ShellFinding.OutputContract(
                    nameof(HostOutputKind.Skin),
                    Entry,
                    $"Skin output requires exactly one concrete {SkinMetadataName} entry, found none",
                    SourceSite.None)]),
                [var single] => ([single], foreignFindings),
                var multiple => ([], [
                    .. foreignFindings,
                    .. multiple.Select(method => (ShellFinding)new ShellFinding.OutputContract(
                        nameof(HostOutputKind.Skin),
                        method.Name,
                        $"Skin output requires exactly one concrete {SkinMetadataName} class, found {multiple.Length.ToString(CultureInfo.InvariantCulture)}: {string.Join(", ", multiple.Select(static item => item.Name).OrderBy(static name => name, StringComparer.Ordinal))}",
                        SourceSite.None)),
                ]),
            };
        }

        ImmutableArray<IMethodSymbol> skinInPlugIn = [.. methods.Where(method => !exposedNames.Contains(method.Name) && DerivesFrom(method.Parameters[0].Type, skinBase))];
        ImmutableArray<IMethodSymbol> plugIns = [.. methods.Where(method => !exposedNames.Contains(method.Name) && DerivesFrom(method.Parameters[0].Type, plugInBase))];
        ImmutableArray<IMethodSymbol> ghPlugIns = [.. methods.Where(method => !exposedNames.Contains(method.Name) && DerivesFrom(method.Parameters[0].Type, ghBase))];

        ImmutableArray<ShellFinding> findings = [
            .. skinInPlugIn.Select(method => (ShellFinding)new ShellFinding.OutputContract(
                nameof(HostOutputKind.PlugIn),
                method.Name,
                $"Plug-in output cannot emit {SkinMetadataName}; set RhinoOutputKind to Skin",
                SourceSite.None)),
            .. plugIns.Length > 1
                ? plugIns.Select(method => (ShellFinding)new ShellFinding.OutputContract(
                    nameof(HostOutputKind.PlugIn),
                    method.Name,
                    $"Plug-in output allows at most one {PlugInMetadataName} class, found {plugIns.Length.ToString(CultureInfo.InvariantCulture)}: {string.Join(", ", plugIns.Select(static item => item.Name).OrderBy(static name => name, StringComparer.Ordinal))}",
                    SourceSite.None))
                : [],
            .. ghPlugIns.Length > 1
                ? ghPlugIns.Select(method => (ShellFinding)new ShellFinding.OutputContract(
                    nameof(HostOutputKind.PlugIn),
                    method.Name,
                    $"Plug-in output allows at most one {GrasshopperPluginMetadataName} class, found {ghPlugIns.Length.ToString(CultureInfo.InvariantCulture)}: {string.Join(", ", ghPlugIns.Select(static item => item.Name).OrderBy(static name => name, StringComparer.Ordinal))}",
                    SourceSite.None))
                : [],
        ];

        ImmutableHashSet<IMethodSymbol> rejected = skinInPlugIn
            .Concat(plugIns.Length > 1 ? plugIns : [])
            .Concat(ghPlugIns.Length > 1 ? ghPlugIns : [])
            .ToImmutableHashSet<IMethodSymbol>(SymbolEqualityComparer.Default);

        return ([.. methods.Where(method => !rejected.Contains(method))], findings);
    }

    private static (HostExportPlan? Export, ImmutableArray<ShellFinding> Findings) BuildHostedClass(
        Compilation compilation,
        IMethodSymbol method,
        string className,
        string bindDelegate) {
        ITypeSymbol host = method.Parameters[0].Type;
        HostSurface surface = BuildHostSurface(compilation, host);

        ImmutableArray<(IParameterSymbol Parameter, InputResolution Resolution)> inputs = [
            .. method.Parameters.Skip(1).Select(parameter => (parameter, MatchInput(compilation, surface, parameter))),
        ];

        string boundFieldName = UniqueGeneratedName(surface, "_shellBound");
        string membersFieldName = UniqueGeneratedName(surface, "_shellMembers");
        string bindMethodName = UniqueGeneratedName(surface, "BindShell");
        string membersAccess = $"({boundFieldName} ? {membersFieldName} : {bindMethodName}())";

        ImmutableArray<CallbackSpec> leaves = [.. LeafCallbacks(method.ReturnType, method.Parameters[0].Name, membersAccess)];
        ImmutableArray<ShellFinding> leafCollisionFindings = DetectProjectionCollisions(className, leaves, SourceSite.None);

        bool isSkinHost = DerivesFrom(host, compilation.GetTypeByMetadataName(SkinMetadataName));
        bool hasEtoApplication = compilation.GetTypeByMetadataName(EtoApplicationMetadataName) is not null;

        ImmutableArray<(CallbackSpec Callback, OverrideResolution Resolution)> resolvedOverrides = [
            .. leaves.Select(callback => (callback, MatchOverride(compilation, surface, callback, isSkinHost, hasEtoApplication))),
        ];

        ImmutableArray<ShellFinding> inputFindings = [
            .. inputs.Select(input => input.Resolution switch {
                InputResolution.Matched => (ShellFinding?)null,
                InputResolution.Missing => new ShellFinding.MissingInput(className, input.Parameter.Name, host.Name, SourceSite.None),
                InputResolution.Ambiguous ambiguous => new ShellFinding.AmbiguousHostMember(
                    className,
                    input.Parameter.Name,
                    host.Name,
                    string.Join("; ", ambiguous.Signatures),
                    SourceSite.None),
            }).OfType<ShellFinding>(),
        ];

        ImmutableArray<ShellFinding> overrideFindings = [
            .. resolvedOverrides.Select(item => item.Resolution switch {
                OverrideResolution.Matched => (ShellFinding?)null,
                OverrideResolution.Missing => new ShellFinding.MissingOverride(className, item.Callback.Member, host.Name, SourceSite.None),
                OverrideResolution.Ambiguous ambiguous => new ShellFinding.AmbiguousHostMember(
                    className,
                    item.Callback.Member,
                    host.Name,
                    string.Join("; ", ambiguous.Signatures),
                    SourceSite.None),
            }).OfType<ShellFinding>(),
        ];

        ImmutableArray<OverrideResolution.Matched> matchedOverrides = [
            .. resolvedOverrides.Select(static item => item.Resolution).OfType<OverrideResolution.Matched>(),
        ];
        ImmutableArray<ShellFinding> slotCollisions = DetectSlotCollisions(className, matchedOverrides, SourceSite.None);
        ImmutableArray<ShellFinding> missingAbstracts = DetectMissingAbstracts(surface, className, host, matchedOverrides, SourceSite.None);

        ImmutableArray<ShellFinding> allFindings = [
            .. inputFindings,
            .. leafCollisionFindings,
            .. overrideFindings,
            .. slotCollisions,
            .. missingAbstracts,
        ];
        if (!allFindings.IsEmpty)
            return (null, allFindings);

        ImmutableArray<HostMirrorDelegatePlan> mirrors = [
            .. inputs.Select(input => input switch {
                ({ Type.SpecialType: SpecialType.System_Delegate } parameter, InputResolution.Matched { Member: IMethodSymbol reader }) =>
                    new HostMirrorDelegatePlan(
                        Identifier(method.Name + parameter.Name),
                        Name(reader.ReturnType),
                        new([.. reader.Parameters.Select(static argument => argument.ToDisplayString(s_signature))])),
                _ => null,
            }).OfType<HostMirrorDelegatePlan>(),
        ];

        ImmutableArray<string> bindArguments = [
            "this",
            .. inputs.Select(input => input switch {
                ({ Type.SpecialType: SpecialType.System_Delegate } parameter, InputResolution.Matched { Member: var member }) =>
                    $"new {Identifier(method.Name + parameter.Name)}({Identifier(member.Name)})",
                ({ Type.TypeKind: TypeKind.Delegate }, InputResolution.Matched { Member: IPropertySymbol property }) =>
                    $"() => {Identifier(property.Name)}",
                (_, InputResolution.Matched { Member: var member }) => Identifier(member.Name),
                _ => "",
            }),
        ];

        ImmutableArray<HostOverridePlan> overrides = [
            .. matchedOverrides
                .Select(static matched => matched.Plan)
                .OrderBy(static plan => plan.MemberName, StringComparer.Ordinal)
                .ThenBy(static plan => plan.SignatureText, StringComparer.Ordinal),
        ];

        return (new HostExportPlan.HostedClass(
            className,
            Name(host),
            method.Name,
            bindDelegate,
            Name(method.ReturnType),
            boundFieldName,
            membersFieldName,
            bindMethodName,
            new(mirrors),
            new(bindArguments),
            new(overrides)), []);
    }

    private static string UniqueGeneratedName(HostSurface surface, string preferred)
        => !surface.ByName.Contains(preferred) ? preferred : UniqueGeneratedName(surface, "_" + preferred);

    private static ImmutableArray<string> CollectSharedHostAssemblies(
        Compilation compilation,
        ImmutableArray<IMethodSymbol> methods,
        IAssemblySymbol bodyAssembly) {
        HashSet<string> names = new(StringComparer.OrdinalIgnoreCase);
        void AddAssembly(IAssemblySymbol? assembly) {
            if (assembly is not null && !SymbolEqualityComparer.Default.Equals(assembly, bodyAssembly))
                _ = names.Add(assembly.Identity.Name);
        }

        void AddType(ITypeSymbol? type) {
            switch (type) {
                case null:
                    break;
                case IArrayTypeSymbol array:
                    AddType(array.ElementType);
                    break;
                case IPointerTypeSymbol pointer:
                    AddType(pointer.PointedAtType);
                    break;
                case INamedTypeSymbol named:
                    AddAssembly(named.ContainingAssembly);
                    foreach (ITypeSymbol argument in named.TypeArguments)
                        AddType(argument);
                    break;
                default:
                    AddAssembly(type.ContainingAssembly);
                    break;
            }
        }

        AddAssembly(compilation.ObjectType.ContainingAssembly);
        foreach (IMethodSymbol method in methods) {
            ITypeSymbol host = method.Parameters[0].Type;
            foreach (ITypeSymbol baseType in Bases(host)) {
                AddType(baseType);
                if (baseType.ContainingAssembly is { } hostAssembly && !SymbolEqualityComparer.Default.Equals(hostAssembly, bodyAssembly))
                    foreach (AssemblyIdentity reference in hostAssembly.Modules.SelectMany(static module => module.ReferencedAssemblies))
                        if (!string.Equals(reference.Name, bodyAssembly.Identity.Name, StringComparison.OrdinalIgnoreCase))
                            _ = names.Add(reference.Name);
            }

            foreach (INamedTypeSymbol face in host.AllInterfaces)
                AddType(face);

            foreach (IParameterSymbol parameter in method.Parameters)
                AddType(parameter.Type);

            AddType(method.ReturnType);
        }

        return [.. names.OrderBy(static name => name, StringComparer.OrdinalIgnoreCase)];
    }

    private static ImmutableHashSet<string> CollectHostClosureAssemblies(Compilation compilation, ITypeSymbol host) {
        HashSet<string> names = new(StringComparer.OrdinalIgnoreCase);
        if (compilation.ObjectType.ContainingAssembly is { } corlib)
            _ = names.Add(corlib.Identity.Name);

        foreach (ITypeSymbol baseType in Bases(host)) {
            if (baseType.ContainingAssembly is { } assembly) {
                _ = names.Add(assembly.Identity.Name);
                foreach (AssemblyIdentity reference in assembly.Modules.SelectMany(static module => module.ReferencedAssemblies))
                    _ = names.Add(reference.Name);
            }
        }

        foreach (INamedTypeSymbol face in host.AllInterfaces)
            if (face.ContainingAssembly is { } assembly)
                _ = names.Add(assembly.Identity.Name);

        return names.ToImmutableHashSet(StringComparer.OrdinalIgnoreCase);
    }

    // --- [DECLARATIONS]

    private static ImmutableArray<INamedTypeSymbol> ResolveCandidates(
        Compilation compilation,
        EquatableArray<SyntaxCandidate> candidates,
        bool requiresExplicitBase,
        CancellationToken token) {
        if (candidates.IsEmpty)
            return [];

        Dictionary<string, ImmutableArray<SyntaxTree>>? treesByPath = null;
        ImmutableArray<INamedTypeSymbol>.Builder resolved = ImmutableArray.CreateBuilder<INamedTypeSymbol>();
        HashSet<INamedTypeSymbol> seen = new(SymbolEqualityComparer.Default);

        foreach (SyntaxCandidate candidate in candidates) {
            token.ThrowIfCancellationRequested();
            if (requiresExplicitBase && !candidate.HasBaseList)
                continue;

            INamedTypeSymbol? symbol = !candidate.IsFileLocal
                ? compilation.Assembly.GetTypeByMetadataName(candidate.MetadataName)
                : null;
            symbol ??= ResolveFromSyntaxTree(compilation, candidate, ref treesByPath, token);

            if (symbol is { IsImplicitlyDeclared: false, IsGenericType: false, IsStatic: false, TypeKind: TypeKind.Class or TypeKind.Struct }
                && seen.Add(symbol))
                resolved.Add(symbol);
        }

        return [
            .. resolved.ToImmutable()
                .OrderBy(static type => Name(type), StringComparer.Ordinal)
                .ThenBy(static type => CanonicalSite(type).SortPath, StringComparer.Ordinal)
                .ThenBy(static type => CanonicalSite(type).Span.Start),
        ];
    }

    private static INamedTypeSymbol? ResolveFromSyntaxTree(
        Compilation compilation,
        SyntaxCandidate candidate,
        ref Dictionary<string, ImmutableArray<SyntaxTree>>? treesByPath,
        CancellationToken token) {
        treesByPath ??= compilation.SyntaxTrees
            .GroupBy(static tree => tree.FilePath, StringComparer.Ordinal)
            .ToDictionary(static group => group.Key, static group => group.ToImmutableArray(), StringComparer.Ordinal);

        if (!treesByPath.TryGetValue(candidate.TreePath, out ImmutableArray<SyntaxTree> trees))
            return null;

        foreach (SyntaxTree tree in trees) {
            SyntaxNode root = tree.GetRoot(token);
            if (candidate.IdentifierStart < 0 || candidate.IdentifierStart >= root.FullSpan.End)
                continue;

            SyntaxToken identifier = root.FindToken(candidate.IdentifierStart);
            if (identifier.Parent is TypeDeclarationSyntax declaration
                && declaration.Identifier.SpanStart == candidate.IdentifierStart
                && string.Equals(declaration.Identifier.ValueText, candidate.SimpleName, StringComparison.Ordinal)
                && compilation.GetSemanticModel(tree).GetDeclaredSymbol(declaration, token) is INamedTypeSymbol named)
                return named;
        }

        return null;
    }

    private static SourceSite CanonicalSite(ISymbol symbol)
        => symbol.Locations
            .Where(static location => location.IsInSource)
            .Select(SourceSite.From)
            .OrderBy(static site => site.Mapped.IsValid ? site.Mapped.Path : site.SortPath, StringComparer.Ordinal)
            .ThenBy(static site => site.SortPath, StringComparer.Ordinal)
            .ThenBy(static site => site.Span.Start)
            .FirstOrDefault() ?? SourceSite.None;

    private static bool Reachable(Compilation compilation, INamedTypeSymbol type)
        => !type.IsFileLocal
            && compilation.IsSymbolAccessibleWithin(type, compilation.Assembly)
            && (type.ContainingType is null || Reachable(compilation, type.ContainingType));

    private static bool DerivesFrom(ITypeSymbol type, INamedTypeSymbol? baseType)
        => baseType is not null
            && Bases(type).Any(candidate => SymbolEqualityComparer.Default.Equals(candidate, baseType));

    // --- [CONSTRAINTS]

    private static ImmutableArray<IMethodSymbol> MostSpecific(
        Compilation compilation,
        INamedTypeSymbol type,
        ImmutableArray<IMethodSymbol> operations,
        CancellationToken token) {
        token.ThrowIfCancellationRequested();
        ImmutableArray<IMethodSymbol> matched = [
            .. operations.Where(operation => Satisfies(compilation, operation.TypeParameters[0], type)),
        ];
        return [
            .. matched
                .Where(held => !matched.Any(other => !SymbolEqualityComparer.Default.Equals(other, held)
                    && Implies(compilation, type, other.TypeParameters[0], held.TypeParameters[0])
                    && !Implies(compilation, type, held.TypeParameters[0], other.TypeParameters[0])))
                .OrderBy(static method => DiagnosticSignature(method), StringComparer.Ordinal),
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
                || narrow.ConstraintTypes.Any(static constraint => constraint is
                    { TypeKind: TypeKind.Class, SpecialType: not (SpecialType.System_Object or SpecialType.System_ValueType or SpecialType.System_Enum) }))
            && wide.ConstraintTypes.All(wanted =>
                wanted.SpecialType is SpecialType.System_Object
                || (wanted.SpecialType is SpecialType.System_ValueType && (narrow.HasValueTypeConstraint || narrow.HasUnmanagedTypeConstraint))
                || narrow.ConstraintTypes.Any(held => Fits(
                    compilation,
                    Substitute(compilation, held, narrow, type),
                    Substitute(compilation, wanted, wide, type))));

    private static bool Satisfies(Compilation compilation, ITypeParameterSymbol parameter, INamedTypeSymbol type)
        => (!type.IsRefLikeType || parameter.AllowsRefLikeType)
            && (!parameter.HasReferenceTypeConstraint || type.IsReferenceType)
            && (!parameter.HasValueTypeConstraint || (type.IsValueType && !type.IsRefLikeType && type.OriginalDefinition.SpecialType is not SpecialType.System_Nullable_T))
            && (!parameter.HasUnmanagedTypeConstraint || (type.IsUnmanagedType && !type.IsRefLikeType))
            && (!parameter.HasNotNullConstraint || type.OriginalDefinition.SpecialType is not SpecialType.System_Nullable_T)
            && (!parameter.HasConstructorConstraint || type.IsValueType || (!type.IsAbstract && type.InstanceConstructors.Any(static constructor =>
                constructor is { Parameters.IsEmpty: true, DeclaredAccessibility: Accessibility.Public })))
            && parameter.ConstraintTypes.All(constraint => Fits(compilation, type, Substitute(compilation, constraint, parameter, type)));

    private static bool Fits(Compilation compilation, ITypeSymbol supplied, ITypeSymbol wanted)
        => compilation.ClassifyConversion(supplied, wanted) is { IsIdentity: true }
            or { IsImplicit: true, IsReference: true }
            or { IsImplicit: true, IsBoxing: true };

    private static ITypeSymbol Substitute(Compilation compilation, ITypeSymbol type, ITypeParameterSymbol parameter, ITypeSymbol argument)
        => type switch {
            ITypeParameterSymbol held when SymbolEqualityComparer.Default.Equals(held, parameter) => argument,
            INamedTypeSymbol { IsGenericType: true } named
                => named.ConstructedFrom.Construct([.. named.TypeArguments.Select(held => Substitute(compilation, held, parameter, argument))]),
            IArrayTypeSymbol array => compilation.CreateArrayTypeSymbol(Substitute(compilation, array.ElementType, parameter, argument), array.Rank),
            _ => type,
        };

    // --- [CONTRACTS]

    private sealed record HostSurface(ILookup<string, ISymbol> ByName, ImmutableArray<ISymbol> RequiredAbstracts);

    private closed record InputResolution {
        internal sealed record Matched(ISymbol Member) : InputResolution;

        internal sealed record Missing : InputResolution;

        internal sealed record Ambiguous(ImmutableArray<string> Signatures) : InputResolution;
    }

    private closed record OverrideResolution {
        internal sealed record Matched(ISymbol Slot, string CallbackMember, HostOverridePlan Plan) : OverrideResolution;

        internal sealed record Missing : OverrideResolution;

        internal sealed record Ambiguous(ImmutableArray<string> Signatures) : OverrideResolution;
    }

    private sealed record CallbackSpec(
        string Member,
        string Path,
        string TypeText,
        string SourceSignature,
        ImmutableArray<IParameterSymbol> Inputs,
        ITypeSymbol Result,
        bool Projected,
        bool Invoked) {
        internal static CallbackSpec FromType(ITypeSymbol type, string member, string path, string sourceSignature, bool projected)
            => type is INamedTypeSymbol { DelegateInvokeMethod: { } invoke }
                ? new(member, path, Name(type), sourceSignature, invoke.Parameters, invoke.ReturnType, projected, Invoked: true)
                : new(member, path, Name(type), sourceSignature, [], type, projected, Invoked: false);
    }

    private static HostSurface BuildHostSurface(Compilation compilation, ITypeSymbol host) {
        ImmutableArray<ISymbol> visible = [
            .. Bases(host)
                .SelectMany(static type => type.GetMembers())
                .Where(member => member is IMethodSymbol { MethodKind: MethodKind.Ordinary } or IPropertySymbol { IsIndexer: false }
                    && IsAccessibleToDerived(compilation, member))
                .GroupBy(static member => Root(member), SymbolEqualityComparer.Default)
                .Select(static slot => slot.First()),
        ];

        ImmutableArray<ISymbol> unshadowed = DeduplicateShadowed(visible);
        ImmutableArray<ISymbol> abstracts = [
            .. unshadowed
                .Where(static member => !member.IsStatic && member.IsAbstract)
                .OrderBy(static member => DiagnosticSignature(member), StringComparer.Ordinal),
        ];

        return new(unshadowed.ToLookup(static member => member.Name, StringComparer.OrdinalIgnoreCase), abstracts);
    }

    private static bool IsAccessibleToDerived(Compilation compilation, ISymbol member)
        => member.DeclaredAccessibility switch {
            Accessibility.Public or Accessibility.Protected or Accessibility.ProtectedOrInternal => true,
            Accessibility.Internal or Accessibility.ProtectedAndInternal =>
                SymbolEqualityComparer.Default.Equals(member.ContainingAssembly, compilation.Assembly)
                || member.ContainingAssembly.GivesAccessTo(compilation.Assembly),
            _ => false,
        };

    private static ImmutableArray<ISymbol> DeduplicateShadowed(ImmutableArray<ISymbol> members) {
        HashSet<string> seen = new(StringComparer.Ordinal);
        ImmutableArray<ISymbol>.Builder kept = ImmutableArray.CreateBuilder<ISymbol>();
        foreach (ISymbol member in members)
            if (seen.Add(ShadowKey(member)))
                kept.Add(member);
        return kept.ToImmutable();
    }

    private static string ShadowKey(ISymbol member)
        => member switch {
            IMethodSymbol method => $"M:{method.Name}`{method.Arity.ToString(CultureInfo.InvariantCulture)}({string.Join(",", method.Parameters.Select(static parameter => $"{parameter.RefKind}:{Name(parameter.Type)}"))})",
            IPropertySymbol property => $"P:{property.Name}",
            _ => member.Name,
        };

    private static ISymbol Root(ISymbol member)
        => member switch {
            IMethodSymbol { OverriddenMethod: { } method } => Root(method),
            IPropertySymbol { OverriddenProperty: { } property } => Root(property),
            _ => member,
        };

    private static IEnumerable<ITypeSymbol> Bases(ITypeSymbol? type) => type is null ? [] : Bases(type.BaseType).Prepend(type);

    private static IEnumerable<ISymbol> Candidates(ILookup<string, ISymbol> hosted, string name)
        => !hosted.Contains(name) && name.LastIndexOf("By", StringComparison.Ordinal) is > 0 and var at && at + 2 < name.Length && char.IsUpper(name[at + 2])
            ? hosted[name[..at]]
            : hosted[name];

    private static IMethodSymbol? RecordConstructor(ITypeSymbol type)
        => type is INamedTypeSymbol { IsRecord: true } record
            ? record.InstanceConstructors
                .Where(constructor => constructor.DeclaredAccessibility is Accessibility.Public
                    && !(constructor.Parameters is [var only] && SymbolEqualityComparer.Default.Equals(only.Type, record)))
                .OrderByDescending(static constructor => constructor.Parameters.Length)
                .FirstOrDefault()
            : null;

    private static IEnumerable<CallbackSpec> ProjectCallbacks(
        ITypeSymbol type,
        IAssemblySymbol owner,
        ITypeSymbol host,
        ImmutableHashSet<string> hostClosure,
        string? member,
        string path) {
        if (type is INamedTypeSymbol { IsTupleType: true } tuple)
            return tuple.TupleElements.SelectMany(element => ProjectCallbacks(element.Type, owner, host, hostClosure, element.Name, $"{path}.{Identifier(element.Name)}"));

        ImmutableArray<ISymbol> declared = type is INamedTypeSymbol { TypeKind: TypeKind.Class } && SymbolEqualityComparer.Default.Equals(type.ContainingAssembly, owner)
            ? [
                .. type.GetMembers()
                    .Where(static symbol => symbol is IMethodSymbol { MethodKind: MethodKind.Ordinary, DeclaredAccessibility: Accessibility.Public, IsImplicitlyDeclared: false }
                        or IPropertySymbol { IsIndexer: false, GetMethod.DeclaredAccessibility: Accessibility.Public })
                    .OrderBy(static symbol => symbol.Name, StringComparer.Ordinal)
                    .ThenBy(static symbol => DiagnosticSignature(symbol), StringComparer.Ordinal),
            ]
            : [];

        return declared.IsEmpty
            ? [CallbackSpec.FromType(type, member ?? path, path, DiagnosticSignature(type), projected: member is not null)]
            : declared.Select(symbol => {
                string source = $"{(symbol.IsStatic ? Name(type) : path)}.{Identifier(symbol.Name)}";
                return symbol switch {
                    IMethodSymbol method => new CallbackSpec(
                        symbol.Name,
                        source,
                        MethodDelegateType(method),
                        DiagnosticSignature(method),
                        method.Parameters,
                        method.ReturnType,
                        Projected: true,
                        Invoked: true),
                    IPropertySymbol property => ProjectPropertyCallback(property, source, host, owner, hostClosure),
                    _ => CallbackSpec.FromType(type, symbol.Name, source, DiagnosticSignature(symbol), projected: true),
                };
            });
    }

    private static CallbackSpec ProjectPropertyCallback(
        IPropertySymbol property,
        string source,
        ITypeSymbol host,
        IAssemblySymbol owner,
        ImmutableHashSet<string> hostClosure) {
        if (property.Type is INamedTypeSymbol { TypeKind: TypeKind.Delegate, DelegateInvokeMethod: { } invoke } delegateType) {
            if (IsHostBoundaryDelegate(delegateType, host, owner, hostClosure))
                return CallbackSpec.FromType(delegateType, property.Name, source, DiagnosticSignature(property), projected: true);

            bool hasByRef = invoke.Parameters.Any(static parameter => parameter.RefKind is not RefKind.None || parameter.Type.IsRefLikeType)
                || invoke.ReturnType.IsRefLikeType;
            return !hasByRef && AllHostOwnedTypes(invoke, host, owner, hostClosure)
                ? new CallbackSpec(
                    property.Name,
                    $"{source}.Invoke",
                    MethodDelegateType(invoke),
                    DiagnosticSignature(property),
                    invoke.Parameters,
                    invoke.ReturnType,
                    Projected: true,
                    Invoked: true)
                : CallbackSpec.FromType(delegateType, property.Name, source, DiagnosticSignature(property), projected: true);
        }

        return new CallbackSpec(
            property.Name,
            $"() => {source}",
            $"System.Func<{Name(property.Type)}>",
            DiagnosticSignature(property),
            [],
            property.Type,
            Projected: true,
            Invoked: true);
    }

    private static IEnumerable<CallbackSpec> LeafCallbacks(ITypeSymbol type, string member, string path)
        => type is INamedTypeSymbol { IsTupleType: true } tuple
            ? tuple.TupleElements.SelectMany(element => LeafCallbacks(element.Type, element.Name, $"{path}.{Identifier(element.Name)}"))
            : [CallbackSpec.FromType(type, member, path, DiagnosticSignature(type), projected: true)];

    private static ImmutableArray<ShellFinding> DetectProjectionCollisions(string subject, ImmutableArray<CallbackSpec> callbacks, SourceSite site)
        => [
            .. callbacks.Where(static callback => callback.Projected)
                .GroupBy(static callback => callback.Member, StringComparer.Ordinal)
                .Where(static group => group.Skip(1).Any())
                .OrderBy(static group => group.Key, StringComparer.Ordinal)
                .Select(group => (ShellFinding)new ShellFinding.CollidingProjection(
                    subject,
                    group.Key,
                    string.Join("; ", group.Select(static item => item.SourceSignature).OrderBy(static text => text, StringComparer.Ordinal)),
                    site)),
        ];

    private static ImmutableArray<ShellFinding> ValidateOverrides(
        Compilation compilation,
        HostSurface surface,
        string subject,
        ITypeSymbol host,
        ImmutableArray<CallbackSpec> callbacks,
        SourceSite site) {
        ImmutableArray<(CallbackSpec Callback, OverrideResolution Resolution)> resolved = [
            .. callbacks.Select(callback => (callback, MatchOverride(compilation, surface, callback, isSkinHost: false, hasEtoApplication: false))),
        ];
        ImmutableArray<OverrideResolution.Matched> matched = [.. resolved.Select(static item => item.Resolution).OfType<OverrideResolution.Matched>()];
        return [
            .. resolved.Select(item => item.Resolution switch {
                OverrideResolution.Matched => (ShellFinding?)null,
                OverrideResolution.Missing => new ShellFinding.MissingOverride(subject, item.Callback.Member, host.Name, site),
                OverrideResolution.Ambiguous ambiguous => new ShellFinding.AmbiguousHostMember(
                    subject,
                    item.Callback.Member,
                    host.Name,
                    string.Join("; ", ambiguous.Signatures),
                    site),
            }).OfType<ShellFinding>(),
            .. DetectSlotCollisions(subject, matched, site),
            .. DetectMissingAbstracts(surface, subject, host, matched, site),
        ];
    }

    private static ImmutableArray<ShellFinding> DetectSlotCollisions(string subject, ImmutableArray<OverrideResolution.Matched> matched, SourceSite site)
        => [
            .. matched.GroupBy<OverrideResolution.Matched, ISymbol>(static item => item.Slot, SymbolEqualityComparer.Default)
                .Where(static group => group.Skip(1).Any())
                .OrderBy(static group => DiagnosticSignature(group.Key), StringComparer.Ordinal)
                .Select(group => (ShellFinding)new ShellFinding.CollidingProjection(
                    subject,
                    DiagnosticSignature(group.Key),
                    string.Join(", ", group.Select(static item => item.CallbackMember).OrderBy(static name => name, StringComparer.Ordinal)),
                    site)),
        ];

    private static ImmutableArray<ShellFinding> DetectMissingAbstracts(
        HostSurface surface,
        string subject,
        ITypeSymbol host,
        ImmutableArray<OverrideResolution.Matched> matched,
        SourceSite site) {
        ImmutableHashSet<ISymbol> implemented = matched
            .Select(static item => item.Slot)
            .ToImmutableHashSet<ISymbol>(SymbolEqualityComparer.Default);
        return [
            .. surface.RequiredAbstracts
                .Where(required => !implemented.Contains(Root(required)))
                .Select(required => (ShellFinding)new ShellFinding.MissingAbstractMember(subject, DiagnosticSignature(required), host.Name, site)),
        ];
    }

    private static InputResolution MatchInput(Compilation compilation, HostSurface surface, IParameterSymbol parameter) {
        IMethodSymbol? invoke = (parameter.Type as INamedTypeSymbol)?.DelegateInvokeMethod;
        ImmutableArray<(ISymbol Member, bool Exact)> matches = [
            .. Candidates(surface.ByName, parameter.Name)
                .Select(member => EvaluateInput(compilation, member, parameter, invoke))
                .Where(static candidate => candidate.Valid)
                .Select(static candidate => (candidate.Member, candidate.Exact)),
        ];
        if (matches.IsEmpty)
            return new InputResolution.Missing();

        bool bestExact = matches.Any(static candidate => candidate.Exact);
        ImmutableArray<ISymbol> best = [.. matches.Where(candidate => candidate.Exact == bestExact).Select(static candidate => candidate.Member)];
        return best.Length is 1
            ? new InputResolution.Matched(best[0])
            : new InputResolution.Ambiguous([.. best.Select(DiagnosticSignature).OrderBy(static text => text, StringComparer.Ordinal)]);
    }

    private static (ISymbol Member, bool Valid, bool Exact) EvaluateInput(
        Compilation compilation,
        ISymbol member,
        IParameterSymbol parameter,
        IMethodSymbol? invoke)
        => (member, invoke) switch {
            (IMethodSymbol { Arity: 0 }, null) when parameter.Type.SpecialType is SpecialType.System_Delegate => (member, true, false),
            (IPropertySymbol { GetMethod: not null } property, null) => (member, Accepts(compilation, property.Type, parameter.Type), SymbolEqualityComparer.Default.Equals(property.Type, parameter.Type)),
            (IPropertySymbol { GetMethod: not null } property, { Parameters.IsEmpty: true, ReturnsVoid: false }) =>
                (member, Accepts(compilation, property.Type, invoke.ReturnType), SymbolEqualityComparer.Default.Equals(property.Type, invoke.ReturnType)),
            (IMethodSymbol { Arity: 0 } method, { }) when method.Parameters.Length == invoke.Parameters.Length
                && ReturnCompatible(compilation, method.ReturnType, invoke.ReturnType)
                && method.Parameters.Zip(invoke.Parameters, (target, supplied) => InputParameterFits(compilation, target, supplied)).All(static fits => fits) =>
                (member, true,
                    SymbolEqualityComparer.Default.Equals(method.ReturnType, invoke.ReturnType)
                    && method.Parameters.Zip(invoke.Parameters, static (target, supplied) => SymbolEqualityComparer.Default.Equals(target.Type, supplied.Type)).All(static exact => exact)),
            _ => (member, false, false),
        };

    private static bool InputParameterFits(Compilation compilation, IParameterSymbol target, IParameterSymbol supplied)
        => target.RefKind == supplied.RefKind && target.RefKind switch {
            RefKind.Ref or RefKind.Out => SymbolEqualityComparer.Default.Equals(supplied.Type, target.Type),
            _ => Accepts(compilation, supplied.Type, target.Type),
        };

    private static bool ReturnCompatible(Compilation compilation, ITypeSymbol supplied, ITypeSymbol wanted)
        => (supplied.SpecialType is SpecialType.System_Void, wanted.SpecialType is SpecialType.System_Void) switch {
            (true, true) => true,
            (false, false) => Accepts(compilation, supplied, wanted),
            _ => false,
        };

    private static OverrideResolution MatchOverride(
        Compilation compilation,
        HostSurface surface,
        CallbackSpec callback,
        bool isSkinHost,
        bool hasEtoApplication) {
        ImmutableArray<(ISymbol Slot, HostOverridePlan Plan, bool ExactSignature, int NegSkipped, int ExactParamTypes, string Diagnostic)> candidates = [
            .. Candidates(surface.ByName, callback.Member)
                .Where(static member => IsOverridableInstanceMember(member))
                .Select(member => EvaluateOverride(compilation, member, callback, isSkinHost, hasEtoApplication))
                .Where(static item => item.Plan is not null)
                .Select(static item => (item.Slot!, item.Plan!, item.ExactSignature, item.NegSkipped, item.ExactParamTypes, item.Diagnostic!)),
        ];

        if (candidates.IsEmpty)
            return new OverrideResolution.Missing();

        (bool ExactSignature, int NegSkipped, int ExactParamTypes) topRank = candidates
            .Select(static item => (item.ExactSignature, item.NegSkipped, item.ExactParamTypes))
            .OrderByDescending(static rank => rank.ExactSignature)
            .ThenByDescending(static rank => rank.NegSkipped)
            .ThenByDescending(static rank => rank.ExactParamTypes)
            .First();

        ImmutableArray<(ISymbol Slot, HostOverridePlan Plan, bool ExactSignature, int NegSkipped, int ExactParamTypes, string Diagnostic)> best = [
            .. candidates.Where(item => (item.ExactSignature, item.NegSkipped, item.ExactParamTypes) == topRank),
        ];

        return best.Length is 1
            ? new OverrideResolution.Matched(best[0].Slot, callback.Member, best[0].Plan)
            : new OverrideResolution.Ambiguous([.. best.Select(static item => item.Diagnostic).OrderBy(static text => text, StringComparer.Ordinal)]);
    }

    private static bool IsOverridableInstanceMember(ISymbol member)
        => member switch {
            IMethodSymbol { IsStatic: false, IsSealed: false, Arity: 0 } method => method.IsVirtual || method.IsAbstract || method.IsOverride,
            IPropertySymbol { IsStatic: false, IsSealed: false, GetMethod: { IsStatic: false, IsSealed: false } getter, SetMethod: not { IsAbstract: true } }
                => getter.IsVirtual || getter.IsAbstract || getter.IsOverride,
            _ => false,
        };

    private static (ISymbol? Slot, HostOverridePlan? Plan, bool ExactSignature, int NegSkipped, int ExactParamTypes, string? Diagnostic) EvaluateOverride(
        Compilation compilation,
        ISymbol member,
        CallbackSpec callback,
        bool isSkinHost,
        bool hasEtoApplication) {
        ImmutableArray<IParameterSymbol> parameters = member is IMethodSymbol method ? method.Parameters : [];
        ITypeSymbol target = member is IPropertySymbol property ? property.Type : ((IMethodSymbol)member).ReturnType;
        bool targetIsVoid = target.SpecialType is SpecialType.System_Void;
        bool hasOut = parameters.Any(static parameter => parameter.RefKind is RefKind.Out);

        string inherited = "base." + Identifier(member.Name) + (member is IMethodSymbol
            ? $"({string.Join(", ", parameters.Select(static parameter => FormatBaseArgument(parameter)))})"
            : "");

        (bool argumentsValid, ImmutableArray<string> arguments, ImmutableHashSet<int> directlyBoundOutputs, int exactParamTypes)
            = MatchCallbackArguments(compilation, member, parameters, target, targetIsVoid, hasOut, inherited, callback.Inputs);
        if (!argumentsValid)
            return default;

        ImmutableArray<IParameterSymbol> unboundOutputs = [
            .. parameters.Where(parameter => parameter.RefKind is RefKind.Ref or RefKind.Out && !directlyBoundOutputs.Contains(parameter.Ordinal)),
        ];

        string call = callback.Invoked ? $"{callback.Path}({string.Join(", ", arguments)})" : callback.Path;
        string? body = BuildOverrideBody(compilation, member, parameters, target, targetIsVoid, unboundOutputs, callback.Result, call, inherited, isSkinHost, hasEtoApplication);
        if (body is null)
            return default;

        bool exactSignature = parameters.Length == callback.Inputs.Length
            && parameters.Zip(callback.Inputs, static (hostParam, callbackParam) =>
                hostParam.RefKind == callbackParam.RefKind && SymbolEqualityComparer.Default.Equals(hostParam.Type, callbackParam.Type)).All(static exact => exact);

        HostOverridePlan plan = new(
            member.Name,
            OverrideAccessibility(compilation, member),
            member.ToDisplayString(s_signature),
            body);

        return (Root(member), plan, exactSignature, -Math.Abs(parameters.Length - callback.Inputs.Length), exactParamTypes, DiagnosticSignature(member));
    }

    private static string FormatBaseArgument(IParameterSymbol parameter)
        => parameter.RefKind switch {
            RefKind.Ref => "ref ",
            RefKind.Out => "out ",
            RefKind.In or RefKind.RefReadOnlyParameter => "in ",
            _ => "",
        } + Identifier(parameter.Name);

    private static (bool Valid, ImmutableArray<string> Arguments, ImmutableHashSet<int> DirectlyBoundOutputs, int ExactParamTypes) MatchCallbackArguments(
        Compilation compilation,
        ISymbol member,
        ImmutableArray<IParameterSymbol> parameters,
        ITypeSymbol target,
        bool targetIsVoid,
        bool hasOut,
        string inherited,
        ImmutableArray<IParameterSymbol> inputs) {
        if (inputs.IsEmpty)
            return (true, [], ImmutableHashSet<int>.Empty, 0);

        ImmutableArray<string>.Builder args = ImmutableArray.CreateBuilder<string>(inputs.Length);
        ImmutableHashSet<int>.Builder directOutputs = ImmutableHashSet.CreateBuilder<int>();
        int first = 0;
        int exactCount = 0;

        foreach (IParameterSymbol input in inputs) {
            IParameterSymbol? matched = parameters.Skip(first).FirstOrDefault(candidate => input.RefKind switch {
                RefKind.Ref => candidate.RefKind is RefKind.Ref && SymbolEqualityComparer.Default.Equals(candidate.Type, input.Type),
                RefKind.Out => candidate.RefKind is RefKind.Out && SymbolEqualityComparer.Default.Equals(candidate.Type, input.Type),
                RefKind.In or RefKind.RefReadOnlyParameter => candidate.RefKind is not RefKind.Out && Accepts(compilation, candidate.Type, input.Type),
                _ => candidate.RefKind is not RefKind.Out && Accepts(compilation, candidate.Type, input.Type),
            });

            if (matched is not null) {
                first = matched.Ordinal + 1;
                if (SymbolEqualityComparer.Default.Equals(matched.Type, input.Type))
                    exactCount++;

                if (input.RefKind is RefKind.Ref or RefKind.Out)
                    _ = directOutputs.Add(matched.Ordinal);

                string prefix = input.RefKind switch {
                    RefKind.Ref => "ref ",
                    RefKind.Out => "out ",
                    RefKind.In or RefKind.RefReadOnlyParameter when matched.RefKind is RefKind.In or RefKind.Ref or RefKind.RefReadOnlyParameter
                        && SymbolEqualityComparer.Default.Equals(matched.Type, input.Type) => "in ",
                    _ => "",
                };
                args.Add(prefix + Identifier(matched.Name));
                continue;
            }

            if (input.RefKind is RefKind.None && !member.IsAbstract && !targetIsVoid && !hasOut && Accepts(compilation, target, input.Type)) {
                args.Add(inherited);
                continue;
            }

            return (false, [], ImmutableHashSet<int>.Empty, 0);
        }

        return (true, args.MoveToImmutable(), directOutputs.ToImmutable(), exactCount);
    }

    private static string? BuildOverrideBody(
        Compilation compilation,
        ISymbol member,
        ImmutableArray<IParameterSymbol> parameters,
        ITypeSymbol target,
        bool targetIsVoid,
        ImmutableArray<IParameterSymbol> unboundOutputs,
        ITypeSymbol result,
        string call,
        string inherited,
        bool isSkinHost,
        bool hasEtoApplication) {
        ImmutableArray<IFieldSymbol> tuple = result is INamedTypeSymbol { IsTupleType: true } tupleType && !unboundOutputs.IsEmpty
            ? tupleType.TupleElements
            : [];

        if (!targetIsVoid && !tuple.IsEmpty) {
            if (tuple.Length != unboundOutputs.Length + 1
                || !Accepts(compilation, tuple[0].Type, target)
                || !tuple.Skip(1).Zip(unboundOutputs, (field, output) => Accepts(compilation, field.Type, output.Type)).All(static fits => fits))
                return null;

            string resultLocal = UniqueLocalName(parameters, "__result");
            return $"{{ (var {resultLocal}, {string.Join(", ", unboundOutputs.Select(static output => Identifier(output.Name)))}) = {call}; return {resultLocal}; }}";
        }

        if (targetIsVoid && unboundOutputs.Any(static output => output.RefKind is RefKind.Out)) {
            if (unboundOutputs.Length is 1 && result.SpecialType is not SpecialType.System_Void && Accepts(compilation, result, unboundOutputs[0].Type))
                return $"{{ {Identifier(unboundOutputs[0].Name)} = {call}; }}";

            if (tuple.Length == unboundOutputs.Length
                && tuple.Zip(unboundOutputs, (field, output) => Accepts(compilation, field.Type, output.Type)).All(static fits => fits))
                return $"{{ ({string.Join(", ", unboundOutputs.Select(static output => Identifier(output.Name)))}) = {call}; }}";

            return null;
        }

        if (targetIsVoid) {
            if (result.SpecialType is not SpecialType.System_Void)
                return null;

            return isSkinHost && hasEtoApplication && string.Equals(member.Name, "ShowSplash", StringComparison.Ordinal)
                ? $"{{ if ({EtoApplicationMetadataName}.Instance is not null) {call}; }}"
                : $"=> {call};";
        }

        if (unboundOutputs.Any(static output => output.RefKind is RefKind.Out) || result.SpecialType is SpecialType.System_Void)
            return null;

        bool isNullableValue = result.OriginalDefinition.SpecialType is SpecialType.System_Nullable_T;
        bool isNullableRef = result.NullableAnnotation is NullableAnnotation.Annotated;
        bool canFallback = !member.IsAbstract && (isNullableRef || isNullableValue);
        ITypeSymbol unwrapped = isNullableValue && result is INamedTypeSymbol nullable ? nullable.TypeArguments[0] : result;

        if (member.IsAbstract && isNullableRef && target.NullableAnnotation is NullableAnnotation.NotAnnotated)
            return null;

        bool directMatch = Accepts(compilation, result, target);
        bool fallbackMatch = canFallback && Accepts(compilation, unwrapped, target);
        if (!directMatch && !fallbackMatch)
            return null;

        string expression = canFallback ? $"{call} ?? {inherited}" : call;
        return isSkinHost && string.Equals(member.Name, "MainRhinoIcon", StringComparison.Ordinal)
            ? $"=> System.OperatingSystem.IsWindows() ? ({expression}) : {inherited};"
            : $"=> {expression};";
    }

    private static string UniqueLocalName(ImmutableArray<IParameterSymbol> parameters, string preferred)
        => parameters.All(parameter => !string.Equals(parameter.Name, preferred, StringComparison.Ordinal))
            ? preferred
            : UniqueLocalName(parameters, "_" + preferred);

    private static string OverrideAccessibility(Compilation compilation, ISymbol member)
        => member.DeclaredAccessibility switch {
            Accessibility.Public => "public",
            Accessibility.Protected => "protected",
            Accessibility.ProtectedOrInternal => SymbolEqualityComparer.Default.Equals(member.ContainingAssembly, compilation.Assembly)
                || member.ContainingAssembly.GivesAccessTo(compilation.Assembly)
                ? "protected internal"
                : "protected",
            Accessibility.ProtectedAndInternal => "private protected",
            Accessibility.Internal => "internal",
            _ => "protected",
        };

    private static bool Accepts(Compilation compilation, ITypeSymbol supplied, ITypeSymbol wanted)
        => supplied.SpecialType is not SpecialType.System_Void
            && wanted.SpecialType is not SpecialType.System_Void
            && (SymbolEqualityComparer.Default.Equals(supplied, wanted)
                || compilation.ClassifyCommonConversion(supplied, wanted) is { IsImplicit: true, IsReference: true });
}
