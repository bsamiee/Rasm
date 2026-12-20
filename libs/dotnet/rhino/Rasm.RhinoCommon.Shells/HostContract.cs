using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;

namespace Rasm.RhinoCommon.Shells;

// --- [SPELLING] ------------------------------------------------------------------------

internal static class Spelling {
    private static readonly SymbolDisplayFormat s_type = SymbolDisplayFormat.FullyQualifiedFormat
        .WithGlobalNamespaceStyle(SymbolDisplayGlobalNamespaceStyle.Omitted)
        .AddMiscellaneousOptions(SymbolDisplayMiscellaneousOptions.IncludeNullableReferenceTypeModifier);

    internal static SymbolDisplayFormat Signature { get; } = s_type
        .WithMemberOptions(SymbolDisplayMemberOptions.IncludeType | SymbolDisplayMemberOptions.IncludeParameters | SymbolDisplayMemberOptions.IncludeRef)
        .WithParameterOptions(SymbolDisplayParameterOptions.IncludeType | SymbolDisplayParameterOptions.IncludeName | SymbolDisplayParameterOptions.IncludeParamsRefOut);

    private static readonly SymbolDisplayFormat s_described = Signature
        .WithMemberOptions(SymbolDisplayMemberOptions.IncludeContainingType | SymbolDisplayMemberOptions.IncludeType | SymbolDisplayMemberOptions.IncludeParameters | SymbolDisplayMemberOptions.IncludeRef)
        .WithGenericsOptions(SymbolDisplayGenericsOptions.IncludeTypeParameters | SymbolDisplayGenericsOptions.IncludeTypeConstraints);

    internal static string Name(ISymbol symbol) => symbol.ToDisplayString(s_type);

    internal static string Described(ISymbol symbol) => symbol.ToDisplayString(s_described);

    internal static string Listed(IEnumerable<ISymbol> symbols) => string.Join("; ", symbols.Select(Described).OrderBy(static text => text, StringComparer.Ordinal));

    internal static string Identifier(string name)
        => SyntaxFacts.GetKeywordKind(name) is SyntaxKind.None && SyntaxFacts.GetContextualKeywordKind(name) is SyntaxKind.None ? name : $"@{name}";

    internal static string Unique(Func<string, bool> taken, string preferred) => taken(preferred) ? Unique(taken, $"_{preferred}") : preferred;

    internal static bool IsTypeRepresentable(ITypeSymbol type)
        => type switch {
            IPointerTypeSymbol or IFunctionPointerTypeSymbol => false,
            { IsRefLikeType: true } => false,
            IArrayTypeSymbol array => IsTypeRepresentable(array.ElementType),
            INamedTypeSymbol named => named.TypeArguments.All(IsTypeRepresentable),
            _ => true,
        };

    internal static bool DelegateRepresentable(IMethodSymbol method)
        => method is { Arity: 0, Parameters.Length: <= 16, ReturnsByRef: false, ReturnsByRefReadonly: false }
            && (method.ReturnsVoid || IsTypeRepresentable(method.ReturnType))
            && method.Parameters.All(static parameter => parameter.RefKind is RefKind.None && IsTypeRepresentable(parameter.Type));

    internal static string Delegate(IMethodSymbol method)
        => (method.ReturnsVoid, Inputs: method.Parameters.Select(static parameter => Name(parameter.Type)).ToImmutableArray()) switch {
            (true, { IsEmpty: true }) => "System.Action",
            (true, var inputs) => $"System.Action<{string.Join(", ", inputs)}>",
            (false, var inputs) => $"System.Func<{string.Join(", ", inputs.Add(Name(method.ReturnType)))}>",
        };

    internal static bool Same(ITypeSymbol left, ITypeSymbol right) => SymbolEqualityComparer.Default.Equals(left, right);

    internal static bool Accepts(Compilation compilation, ITypeSymbol supplied, ITypeSymbol wanted)
        => (supplied.SpecialType, wanted.SpecialType) is not (SpecialType.System_Void, _) and not (_, SpecialType.System_Void)
            && (Same(supplied, wanted) || compilation.ClassifyCommonConversion(supplied, wanted) is { IsImplicit: true, IsReference: true });

    internal static IEnumerable<ITypeSymbol> Bases(ITypeSymbol? type) => type is null ? [] : Bases(type.BaseType).Prepend(type);

    internal static ImmutableArray<T> Best<T, TRank>(IEnumerable<T> items, Func<T, TRank> rank)
        => [.. items.GroupBy(rank).OrderByDescending(static group => group.Key).FirstOrDefault() ?? Enumerable.Empty<T>()];
}

// --- [BOUNDARY] ------------------------------------------------------------------------

internal sealed record Boundary(IAssemblySymbol Bind, ImmutableHashSet<string> Closure) {
    internal static Boundary Of(Compilation compilation, ITypeSymbol host, IAssemblySymbol bind)
        => new(bind, HostAssemblies(compilation, host).ToImmutableHashSet(StringComparer.OrdinalIgnoreCase));

    internal static IEnumerable<string> HostAssemblies(Compilation compilation, ITypeSymbol host)
        => Spelling.Bases(host)
            .Concat(host.AllInterfaces)
            .Select(static type => type.ContainingAssembly)
            .OfType<IAssemblySymbol>()
            .SelectMany(static assembly => assembly.Modules.SelectMany(static module => module.ReferencedAssemblies).Select(static reference => reference.Name).Prepend(assembly.Identity.Name))
            .Prepend(compilation.ObjectType.ContainingAssembly.Identity.Name);

    internal bool Shares(ITypeSymbol type)
        => type switch {
            IArrayTypeSymbol array => Shares(array.ElementType),
            IPointerTypeSymbol pointer => Shares(pointer.PointedAtType),
            INamedTypeSymbol named => named.TypeArguments.All(Shares) && named.ContainingAssembly switch {
                null => true,
                var assembly => !SymbolEqualityComparer.Default.Equals(assembly, Bind) && Closure.Contains(assembly.Identity.Name),
            },
            _ => true,
        };

    internal bool Passable(IMethodSymbol invoke)
        => Spelling.DelegateRepresentable(invoke)
            && (invoke.ReturnsVoid || Shares(invoke.ReturnType))
            && invoke.Parameters.All(parameter => Shares(parameter.Type));

    internal (string Declaration, string Value) Lowered(IParameterSymbol input) {
        string id = Spelling.Identifier(input.Name);
        return input.Type switch {
            INamedTypeSymbol { DelegateInvokeMethod: { } invoke } type when !Shares(type) && Passable(invoke) => ($"{Spelling.Delegate(invoke)} {id}", $"new {Spelling.Name(type)}({id})"),
            INamedTypeSymbol { DelegateInvokeMethod: not null } type when !Shares(type) => ($"System.Delegate {id}", $"{id}.Method.CreateDelegate<{Spelling.Name(type)}>({id}.Target)"),
            _ => (input.ToDisplayString(Spelling.Signature), id),
        };
    }
}

// --- [CALLBACKS] -----------------------------------------------------------------------

internal sealed record Callback(
    string Member,
    string Path,
    string TypeText,
    string Source,
    ImmutableArray<IParameterSymbol> Inputs,
    ITypeSymbol Result,
    bool Projected,
    bool Invoked,
    string? Unrepresentable = null) {
    internal static Callback Of(ITypeSymbol type, string member, string path, string source, bool projected)
        => type is INamedTypeSymbol { DelegateInvokeMethod: { } invoke }
            ? new(member, path, Spelling.Name(type), source, invoke.Parameters, invoke.ReturnType, projected, Invoked: true)
            : new(member, path, Spelling.Name(type), source, [], type, projected, Invoked: false);

    internal static IEnumerable<Callback> Projections(ITypeSymbol type, Boundary boundary, string? member, string path)
        => type switch {
            INamedTypeSymbol { IsTupleType: true } tuple => tuple.TupleElements.SelectMany(element => Projections(element.Type, boundary, element.Name, $"{path}.{Spelling.Identifier(element.Name)}")),
            INamedTypeSymbol { TypeKind: TypeKind.Class } owned when SymbolEqualityComparer.Default.Equals(owned.ContainingAssembly, boundary.Bind) && Declared(owned) is { IsEmpty: false } declared
                => declared.Select(symbol => Lifted(symbol, owned, boundary, path)),
            _ => [Of(type, member ?? path, path, Spelling.Described(type), projected: member is not null)],
        };

    internal static IEnumerable<Callback> Leaves(ITypeSymbol type, string member, string path)
        => type is INamedTypeSymbol { IsTupleType: true } tuple
            ? tuple.TupleElements.SelectMany(element => Leaves(element.Type, element.Name, $"{path}.{Spelling.Identifier(element.Name)}"))
            : [Of(type, member, path, Spelling.Described(type), projected: true)];

    internal static ImmutableArray<ShellFinding> Collisions(string subject, IEnumerable<Callback> callbacks, SourceSite site)
        => [
            .. callbacks.Where(static callback => callback.Projected)
                .GroupBy(static callback => callback.Member, StringComparer.Ordinal)
                .Where(static group => group.Skip(1).Any())
                .Select(group => new ShellFinding.CollidingProjection(
                    subject,
                    group.Key,
                    string.Join("; ", group.Select(static callback => callback.Source).OrderBy(static text => text, StringComparer.Ordinal)),
                    site)),
        ];

    private static ImmutableArray<ISymbol> Declared(INamedTypeSymbol owned)
        => [
            .. owned.GetMembers()
                .Where(static symbol => symbol is IMethodSymbol { MethodKind: MethodKind.Ordinary, DeclaredAccessibility: Accessibility.Public, IsImplicitlyDeclared: false }
                    or IPropertySymbol { IsIndexer: false, GetMethod.DeclaredAccessibility: Accessibility.Public })
                .OrderBy(static symbol => symbol.Name, StringComparer.Ordinal)
                .ThenBy(Spelling.Described, StringComparer.Ordinal),
        ];

    private static Callback Lifted(ISymbol symbol, INamedTypeSymbol owner, Boundary boundary, string path) {
        string source = $"{(symbol.IsStatic ? Spelling.Name(owner) : path)}.{Spelling.Identifier(symbol.Name)}";
        return symbol switch {
            IMethodSymbol method when Spelling.DelegateRepresentable(method)
                => new(method.Name, source, Spelling.Delegate(method), Spelling.Described(method), method.Parameters, method.ReturnType, Projected: true, Invoked: true),
            IMethodSymbol method
                => new(method.Name, source, "", Spelling.Described(method), method.Parameters, method.ReturnType, Projected: true, Invoked: true,
                    Unrepresentable: $"Projected method {Spelling.Described(method)} cannot be represented by System.Func or System.Action"),
            IPropertySymbol { Type: INamedTypeSymbol { DelegateInvokeMethod: { } invoke } type } property when !boundary.Shares(type) && boundary.Passable(invoke)
                => new(property.Name, $"{source}.Invoke", Spelling.Delegate(invoke), Spelling.Described(property), invoke.Parameters, invoke.ReturnType, Projected: true, Invoked: true),
            IPropertySymbol { Type: INamedTypeSymbol { DelegateInvokeMethod: not null } type } property => Of(type, property.Name, source, Spelling.Described(property), projected: true),
            IPropertySymbol property when !property.ReturnsByRef && !property.ReturnsByRefReadonly && Spelling.IsTypeRepresentable(property.Type)
                => new(property.Name, $"() => {source}", $"System.Func<{Spelling.Name(property.Type)}>", Spelling.Described(property), [], property.Type, Projected: true, Invoked: true),
            IPropertySymbol property
                => new(property.Name, source, "", Spelling.Described(property), [], property.Type, Projected: true, Invoked: true,
                    Unrepresentable: $"Projected property {Spelling.Described(property)} cannot be represented by System.Func"),
            _ => Of(owner, symbol.Name, source, Spelling.Described(symbol), projected: true),
        };
    }
}

// --- [SURFACE] -------------------------------------------------------------------------

internal closed record InputMatch {
    internal sealed record Matched(ISymbol Member) : InputMatch;

    internal sealed record Missing : InputMatch;

    internal sealed record Ambiguous(string Candidates) : InputMatch;
}

internal closed record OverrideMatch {
    internal sealed record Matched(ISymbol Slot, string Callback, HostOverride Plan) : OverrideMatch;

    internal sealed record Missing : OverrideMatch;

    internal sealed record Ambiguous(string Candidates) : OverrideMatch;
}

internal sealed record HostSurface(Compilation Compilation, ITypeSymbol Host, ILookup<string, ISymbol> Members, ImmutableArray<ISymbol> Abstracts, bool IsSkinHost, bool HasEtoApplication) {
    private const string SkinMetadataName = "Rhino.Runtime.Skin";
    private const string EtoApplicationMetadataName = "Eto.Forms.Application";
    private sealed record Slot(ISymbol Member, ImmutableArray<IParameterSymbol> Parameters, ITypeSymbol Target, string Inherited) {
        internal bool IsVoid => Target.SpecialType is SpecialType.System_Void;

        internal bool Inherits => !Member.IsAbstract && !IsVoid && !Parameters.Any(static parameter => parameter.RefKind is RefKind.Out);

        internal static Slot? Of(ISymbol member)
            => member switch {
                IMethodSymbol method => new(method, method.Parameters, method.ReturnType,
                    $"base.{Spelling.Identifier(method.Name)}({string.Join(", ", method.Parameters.Select(static parameter => Prefix(parameter.RefKind) + Spelling.Identifier(parameter.Name)))})"),
                IPropertySymbol property => new(property, [], property.Type, $"base.{Spelling.Identifier(property.Name)}"),
                _ => null,
            };
    }

    private sealed record Mapping(ImmutableArray<string> Arguments, ImmutableHashSet<int> Outputs, int Exact, int Next) {
        internal static Mapping Empty { get; } = new([], [], Exact: 0, Next: 0);

        internal Mapping Passing(string argument) => this with { Arguments = Arguments.Add(argument) };

        internal Mapping Bound(IParameterSymbol input, IParameterSymbol matched)
            => new(
                Arguments.Add((input.RefKind, Spelling.Same(matched.Type, input.Type), matched.RefKind) switch {
                    (RefKind.In or RefKind.RefReadOnlyParameter, true, RefKind.In or RefKind.Ref or RefKind.RefReadOnlyParameter) => "in ",
                    (RefKind.In or RefKind.RefReadOnlyParameter, _, _) => "",
                    (var kind, _, _) => Prefix(kind),
                } + Spelling.Identifier(matched.Name)),
                input.RefKind is RefKind.Ref or RefKind.Out ? Outputs.Add(matched.Ordinal) : Outputs,
                Exact + (Spelling.Same(matched.Type, input.Type) ? 1 : 0),
                matched.Ordinal + 1);
    }

    private sealed record Synthesis(ISymbol Member, HostOverride Plan, (bool Exact, int Skipped, int Typed) Rank);

    internal static HostSurface Of(Compilation compilation, ITypeSymbol host) {
        ImmutableArray<ISymbol> visible = [
            .. Spelling.Bases(host)
                .SelectMany(static type => type.GetMembers())
                .Where(member => member is IMethodSymbol { MethodKind: MethodKind.Ordinary } or IPropertySymbol or IEventSymbol && Visible(compilation, member))
                .GroupBy(Root, SymbolEqualityComparer.Default)
                .Select(static slot => slot.First()),
        ];
        ImmutableArray<ISymbol> unshadowed = [
            .. visible
                .Where(static member => member is IMethodSymbol or IPropertySymbol { IsIndexer: false })
                .GroupBy(static member => member switch {
                    IMethodSymbol method => (method.Name, method.Arity, string.Join(",", method.Parameters.Select(static parameter => $"{parameter.RefKind}:{Spelling.Name(parameter.Type)}"))),
                    _ => (member.Name, Arity: -1, ""),
                })
                .Select(static shadowed => shadowed.First()),
        ];
        bool isSkinHost = compilation.GetTypeByMetadataName(SkinMetadataName) is { } skinType
            && Spelling.Bases(host).Any(type => SymbolEqualityComparer.Default.Equals(type, skinType));
        bool hasEtoApplication = isSkinHost && compilation.GetTypeByMetadataName(EtoApplicationMetadataName) is not null;
        return new(
            compilation,
            host,
            unshadowed.ToLookup(static member => member.Name, StringComparer.OrdinalIgnoreCase),
            [.. visible.Where(static member => member is { IsStatic: false, IsAbstract: true }).OrderBy(Spelling.Described, StringComparer.Ordinal)],
            isSkinHost,
            hasEtoApplication);
    }

    internal bool Taken(string name) => Spelling.Bases(Host).Any(type => !type.GetMembers(name).IsEmpty);

    // --- [INPUTS]

    internal InputMatch Input(IParameterSymbol parameter) {
        IEnumerable<(ISymbol Member, bool? Exact)> compatible = Named(parameter.Name).Select(member => (Member: member, Exact: Exactness(member, parameter)))
            .Where(static fit => fit.Exact is not null);
        return Spelling.Best(compatible, static fit => fit.Exact is true) switch {
            [] => new InputMatch.Missing(),
            [var one] => new InputMatch.Matched(one.Member),
            var tied => new InputMatch.Ambiguous(Spelling.Listed(tied.Select(static fit => fit.Member))),
        };
    }

    internal ImmutableArray<ShellFinding> Refusals(string subject, IParameterSymbol input, InputMatch match, SourceSite site)
        => match switch {
            InputMatch.Matched => [],
            InputMatch.Missing => [new ShellFinding.MissingInput(subject, input.Name, Host.Name, site)],
            InputMatch.Ambiguous { Candidates: var candidates } => [new ShellFinding.AmbiguousHostMember(subject, input.Name, Host.Name, candidates, site)],
        };

    private bool? Exactness(ISymbol member, IParameterSymbol parameter)
        => (member, parameter.Type) switch {
            (IMethodSymbol { Arity: 0 }, { SpecialType: SpecialType.System_Delegate }) => false,
            (IPropertySymbol { GetMethod: { } getter } property,
                INamedTypeSymbol { DelegateInvokeMethod: { Parameters.IsEmpty: true, ReturnsVoid: false, ReturnsByRef: false, ReturnsByRefReadonly: false } invoke })
                when Visible(Compilation, getter)
                => Spelling.Accepts(Compilation, property.Type, invoke.ReturnType) ? Spelling.Same(property.Type, invoke.ReturnType) : null,
            (IPropertySymbol { GetMethod: { } getter } property, not INamedTypeSymbol { DelegateInvokeMethod: not null })
                when Visible(Compilation, getter)
                => Spelling.Accepts(Compilation, property.Type, parameter.Type) ? Spelling.Same(property.Type, parameter.Type) : null,
            (IMethodSymbol { Arity: 0 } method, INamedTypeSymbol { DelegateInvokeMethod: { } invoke }) when Callable(method, invoke)
                => Spelling.Same(method.ReturnType, invoke.ReturnType) && method.Parameters.Zip(invoke.Parameters, static (target, supplied) => Spelling.Same(target.Type, supplied.Type)).All(static exact => exact),
            _ => null,
        };

    private bool Callable(IMethodSymbol method, IMethodSymbol invoke)
        => method.Parameters.Length == invoke.Parameters.Length
            && method.ReturnsByRef == invoke.ReturnsByRef && method.ReturnsByRefReadonly == invoke.ReturnsByRefReadonly
            && (method.ReturnsVoid, invoke.ReturnsVoid) switch {
                (true, true) => true,
                (false, false) when method.ReturnsByRef || method.ReturnsByRefReadonly => Spelling.Same(method.ReturnType, invoke.ReturnType),
                (false, false) => Spelling.Accepts(Compilation, method.ReturnType, invoke.ReturnType),
                _ => false,
            }
            && method.Parameters.Zip(invoke.Parameters, (target, supplied) => target.RefKind == supplied.RefKind && target.RefKind switch {
                RefKind.None => Spelling.Accepts(Compilation, supplied.Type, target.Type),
                _ => Spelling.Same(supplied.Type, target.Type),
            }).All(static fits => fits);

    // --- [OVERRIDES]

    internal (ImmutableArray<OverrideMatch.Matched> Matched, ImmutableArray<ShellFinding> Findings) Overrides(string subject, IEnumerable<Callback> callbacks, SourceSite site) {
        ImmutableArray<(Callback Callback, OverrideMatch Match)> resolved = [.. callbacks.Select(callback => (callback, Override(callback)))];
        ImmutableArray<OverrideMatch.Matched> matched = [.. resolved.Select(static row => row.Match).OfType<OverrideMatch.Matched>()];
        ImmutableHashSet<ISymbol> implemented = matched.Select(static row => row.Slot).ToImmutableHashSet(SymbolEqualityComparer.Default);
        return (matched, [
            .. resolved.SelectMany(row => Refusals(subject, row.Callback, row.Match, site)),
            .. matched.GroupBy(static row => row.Slot, SymbolEqualityComparer.Default)
                .Where(static group => group.Skip(1).Any())
                .Select(group => new ShellFinding.CollidingProjection(
                    subject,
                    Spelling.Described(group.Key),
                    string.Join(", ", group.Select(static row => row.Callback).OrderBy(static name => name, StringComparer.Ordinal)),
                    site)),
            .. Abstracts.Where(required => !implemented.Contains(Root(required)))
                .Select(required => new ShellFinding.MissingAbstractMember(subject, Spelling.Described(required), Host.Name, site)),
        ]);
    }

    private ImmutableArray<ShellFinding> Refusals(string subject, Callback callback, OverrideMatch match, SourceSite site)
        => match switch {
            OverrideMatch.Matched => [],
            OverrideMatch.Missing => [new ShellFinding.MissingOverride(subject, callback.Member, Host.Name, site)],
            OverrideMatch.Ambiguous { Candidates: var candidates } => [new ShellFinding.AmbiguousHostMember(subject, callback.Member, Host.Name, candidates, site)],
        };

    private OverrideMatch Override(Callback callback)
        => Spelling.Best(Named(callback.Member).Where(Overridable).Select(member => Synthesized(member, callback)).OfType<Synthesis>(), static synthesis => synthesis.Rank) switch {
            [] => new OverrideMatch.Missing(),
            [var one] => new OverrideMatch.Matched(Root(one.Member), callback.Member, one.Plan),
            var tied => new OverrideMatch.Ambiguous(Spelling.Listed(tied.Select(static synthesis => synthesis.Member))),
        };

    private Synthesis? Synthesized(ISymbol member, Callback callback)
        => Slot.Of(member) is { } slot
            && Mapped(slot, callback.Inputs, Mapping.Empty) is { } mapping
            && Body(slot, [.. slot.Parameters.Where(parameter => parameter.RefKind is RefKind.Ref or RefKind.Out && !mapping.Outputs.Contains(parameter.Ordinal))], callback.Result,
                callback.Invoked ? $"{callback.Path}({string.Join(", ", mapping.Arguments)})" : callback.Path) is { } body
            ? new(member, new HostOverride(member.Name, Access(member), member.ToDisplayString(Spelling.Signature), body), (
                Exact: slot.Parameters.Length == callback.Inputs.Length
                    && slot.Parameters.Zip(callback.Inputs, static (held, wanted) => held.RefKind == wanted.RefKind && Spelling.Same(held.Type, wanted.Type)).All(static exact => exact),
                Skipped: -Math.Abs(slot.Parameters.Length - callback.Inputs.Length),
                Typed: mapping.Exact))
            : null;

    private Mapping? Mapped(Slot slot, ImmutableArray<IParameterSymbol> inputs, Mapping held)
        => held.Arguments.Length < inputs.Length
            ? Advanced(slot, inputs[held.Arguments.Length], held) is { } next ? Mapped(slot, inputs, next) : null
            : held;

    private Mapping? Advanced(Slot slot, IParameterSymbol input, Mapping held) {
        IParameterSymbol? parameter = slot.Parameters.Skip(held.Next).FirstOrDefault(candidate => input.RefKind switch {
            RefKind.Ref or RefKind.Out => candidate.RefKind == input.RefKind && Spelling.Same(candidate.Type, input.Type),
            _ => candidate.RefKind is not RefKind.Out && Spelling.Accepts(Compilation, candidate.Type, input.Type),
        });
        return (parameter, input.RefKind) switch {
            (IParameterSymbol matched, _) => held.Bound(input, matched),
            (null, RefKind.None) when slot.Inherits && Spelling.Accepts(Compilation, slot.Target, input.Type) => held.Passing(slot.Inherited),
            _ => null,
        };
    }

    private string? Body(Slot slot, ImmutableArray<IParameterSymbol> outputs, ITypeSymbol result, string call) {
        ImmutableArray<IFieldSymbol> fields = result is INamedTypeSymbol { IsTupleType: true } tuple && !outputs.IsEmpty ? tuple.TupleElements : [];
        string names = string.Join(", ", outputs.Select(static output => Spelling.Identifier(output.Name)));
        string local = Spelling.Unique(name => slot.Parameters.Any(parameter => string.Equals(parameter.Name, name, StringComparison.Ordinal)), "result");
        return (slot.IsVoid, Out: outputs.Any(static output => output.RefKind is RefKind.Out), Returns: result.SpecialType is not SpecialType.System_Void) switch {
            (false, _, _) when !fields.IsEmpty => fields.Length == outputs.Length + 1 && Spelling.Accepts(Compilation, fields[0].Type, slot.Target) && Fit(fields.Skip(1), outputs)
                ? $"{{ (var {local}, {names}) = {call}; return {local}; }}"
                : null,
            (true, true, true) when outputs is [var single] && Spelling.Accepts(Compilation, result, single.Type) => $"{{ {Spelling.Identifier(single.Name)} = {call}; }}",
            (true, true, _) when fields.Length == outputs.Length && Fit(fields, outputs) => $"{{ ({names}) = {call}; }}",
            (true, false, false) => IsSkinHost && HasEtoApplication && string.Equals(slot.Member.Name, "ShowSplash", StringComparison.Ordinal)
                ? $"{{ if ({EtoApplicationMetadataName}.Instance is not null) {call}; }}"
                : $"=> {call};",
            (true, _, _) or (false, true, _) or (false, false, false) => null,
            (false, false, true) => Valued(slot, result, call),
        };
    }

    private string? Valued(Slot slot, ITypeSymbol result, string call) {
        ITypeSymbol? innerType = result is INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T } nullable ? nullable.TypeArguments[0] : null;
        string? expression = (innerType, result.NullableAnnotation is NullableAnnotation.Annotated, slot.Member.IsAbstract) switch {
            (_, true, true) when slot.Target.NullableAnnotation is not NullableAnnotation.Annotated => null,
            (ITypeSymbol inner, _, false) when Spelling.Accepts(Compilation, result, slot.Target) || Spelling.Accepts(Compilation, inner, slot.Target) => $"{call} ?? {slot.Inherited}",
            (_, true, false) when Spelling.Accepts(Compilation, result, slot.Target) => $"{call} ?? {slot.Inherited}",
            _ when Spelling.Accepts(Compilation, result, slot.Target) => call,
            _ => null,
        };
        return expression is null
            ? null
            : IsSkinHost && string.Equals(slot.Member.Name, "MainRhinoIcon", StringComparison.Ordinal)
                ? $"=> System.OperatingSystem.IsWindows() ? ({expression}) : {slot.Inherited};"
                : $"=> {expression};";
    }

    private bool Fit(IEnumerable<IFieldSymbol> fields, ImmutableArray<IParameterSymbol> outputs)
        => fields.Zip(outputs, (field, output) => Spelling.Accepts(Compilation, field.Type, output.Type)).All(static fits => fits);

    private string Access(ISymbol member)
        => SyntaxFacts.GetText(member.DeclaredAccessibility is Accessibility.ProtectedOrInternal && !Internal(Compilation, member) ? Accessibility.Protected : member.DeclaredAccessibility);

    // --- [MEMBERS]

    private IEnumerable<ISymbol> Named(string name)
        => (Members.Contains(name), name.LastIndexOf("By", StringComparison.Ordinal)) switch {
            (false, > 0 and var at) when at + 2 < name.Length && char.IsUpper(name[at + 2]) => Members[name[..at]],
            _ => Members[name],
        };

    private static bool Overridable(ISymbol member)
        => member switch {
            IMethodSymbol { IsStatic: false, IsSealed: false, Arity: 0, ReturnsByRef: false, ReturnsByRefReadonly: false } method => method.IsVirtual || method.IsAbstract || method.IsOverride,
            IPropertySymbol { IsStatic: false, IsSealed: false, ReturnsByRef: false, ReturnsByRefReadonly: false, GetMethod: { IsSealed: false } getter, SetMethod: not { IsAbstract: true } }
                => getter.IsVirtual || getter.IsAbstract || getter.IsOverride,
            _ => false,
        };

    internal static bool Visible(Compilation compilation, ISymbol member)
        => member.DeclaredAccessibility switch {
            Accessibility.Public or Accessibility.Protected or Accessibility.ProtectedOrInternal => true,
            Accessibility.Internal or Accessibility.ProtectedAndInternal => Internal(compilation, member),
            _ => false,
        };

    private static bool Internal(Compilation compilation, ISymbol member)
        => SymbolEqualityComparer.Default.Equals(member.ContainingAssembly, compilation.Assembly) || member.ContainingAssembly.GivesAccessTo(compilation.Assembly);

    private static string Prefix(RefKind kind)
        => kind switch {
            RefKind.Ref => "ref ",
            RefKind.Out => "out ",
            RefKind.In or RefKind.RefReadOnlyParameter => "in ",
            _ => "",
        };

    internal static ISymbol Root(ISymbol member)
        => member switch {
            IMethodSymbol { OverriddenMethod: { } method } => Root(method),
            IPropertySymbol { OverriddenProperty: { } property } => Root(property),
            IEventSymbol { OverriddenEvent: { } overridden } => Root(overridden),
            _ => member,
        };
}

// --- [CONSTRAINTS] ---------------------------------------------------------------------

internal static class Constraints {
    internal static ImmutableArray<IMethodSymbol> MostSpecific(Compilation compilation, INamedTypeSymbol type, IEnumerable<IMethodSymbol> operations) {
        ImmutableArray<IMethodSymbol> matched = [.. operations.Where(operation => Satisfies(compilation, operation.TypeParameters[0], type))];
        return [
            .. matched
                .Where(held => !matched.Any(other => !SymbolEqualityComparer.Default.Equals(other, held)
                    && Implies(compilation, type, other.TypeParameters[0], held.TypeParameters[0])
                    && !Implies(compilation, type, held.TypeParameters[0], other.TypeParameters[0])))
                .OrderBy(Spelling.Described, StringComparer.Ordinal),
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
            && (!parameter.HasValueTypeConstraint || type is { IsValueType: true, IsRefLikeType: false, OriginalDefinition.SpecialType: not SpecialType.System_Nullable_T })
            && (!parameter.HasUnmanagedTypeConstraint || type is { IsUnmanagedType: true, IsRefLikeType: false })
            && (!parameter.HasNotNullConstraint || type.OriginalDefinition.SpecialType is not SpecialType.System_Nullable_T)
            && (!parameter.HasConstructorConstraint || type.IsValueType || (!type.IsAbstract && type.InstanceConstructors.Any(static constructor =>
                constructor is { Parameters.IsEmpty: true, DeclaredAccessibility: Accessibility.Public })))
            && parameter.ConstraintTypes.All(constraint => Fits(compilation, type, Substitute(compilation, constraint, parameter, type)));

    private static bool Fits(Compilation compilation, ITypeSymbol supplied, ITypeSymbol wanted)
        => compilation.ClassifyConversion(supplied, wanted) is { IsIdentity: true } or { IsImplicit: true, IsReference: true } or { IsImplicit: true, IsBoxing: true };

    private static ITypeSymbol Substitute(Compilation compilation, ITypeSymbol type, ITypeParameterSymbol parameter, ITypeSymbol argument)
        => type switch {
            ITypeParameterSymbol held when SymbolEqualityComparer.Default.Equals(held, parameter) => argument,
            INamedTypeSymbol { IsGenericType: true } named => named.ConstructedFrom.Construct([.. named.TypeArguments.Select(held => Substitute(compilation, held, parameter, argument))]),
            IArrayTypeSymbol array => compilation.CreateArrayTypeSymbol(Substitute(compilation, array.ElementType, parameter, argument), array.Rank),
            _ => type,
        };
}
