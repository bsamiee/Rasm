using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers;

// --- [SERVICES] ------------------------------------------------------------------------

internal static class Known<T> where T : class {
    private static readonly ConditionalWeakTable<Compilation, T> s_compilations = new();

    internal static T For(Compilation compilation, Func<WellKnownTypeProvider, T> make)
        => s_compilations.GetValue(compilation, held => make(WellKnownTypeProvider.GetOrCreate(held)));
}

internal sealed class LanguageExtTypes {
    private static readonly ImmutableArray<string> s_atomMaps = ["LanguageExt.AtomHashMap`2", "LanguageExt.AtomHashMap`3"];
    private static readonly ImmutableArray<string> s_atoms = [
        "LanguageExt.Atom`1", "LanguageExt.Atom`2", "LanguageExt.AtomSeq`1", "LanguageExt.AtomQue`1", "LanguageExt.Ref`1",
        "LanguageExt.VersionHashMap`2", "LanguageExt.VersionHashMap`3", "LanguageExt.VersionHashMap`6",
    ];
    private static readonly ImmutableArray<string> s_resultModules = ["LanguageExt.Fin", "LanguageExt.Either`1", "LanguageExt.Validation`1", "LanguageExt.Try", "LanguageExt.Option"];
    private static readonly ImmutableArray<string> s_effectModules = ["LanguageExt.Eff", "LanguageExt.Eff`1", "LanguageExt.Eff`2"];
    private readonly ImmutableArray<IMethodSymbol> _narrowings;
    private readonly ImmutableArray<INamedTypeSymbol> _results;
    private readonly ImmutableArray<INamedTypeSymbol> _effects;

    private LanguageExtTypes(WellKnownTypeProvider types) {
        Prelude = types.GetOrCreateTypeByMetadataName("LanguageExt.Prelude");
        Fin = types.GetOrCreateTypeByMetadataName("LanguageExt.Fin`1");
        Validation = types.GetOrCreateTypeByMetadataName("LanguageExt.Validation`2");
        Either = types.GetOrCreateTypeByMetadataName("LanguageExt.Either`2");
        Try = types.GetOrCreateTypeByMetadataName("LanguageExt.Try`1");
        Option = types.GetOrCreateTypeByMetadataName("LanguageExt.Option`1");
        Seq = types.GetOrCreateTypeByMetadataName("LanguageExt.Seq`1");
        IOModule = types.GetOrCreateTypeByMetadataName("LanguageExt.IO");
        IO = types.GetOrCreateTypeByMetadataName("LanguageExt.IO`1");
        Kind = types.GetOrCreateTypeByMetadataName("LanguageExt.Traits.K`2");
        Unit = types.GetOrCreateTypeByMetadataName("LanguageExt.Unit");
        Error = types.GetOrCreateTypeByMetadataName("LanguageExt.Common.Error");
        ManyErrors = types.GetOrCreateTypeByMetadataName("LanguageExt.Common.ManyErrors");
        ApplicativeExtensions = types.GetOrCreateTypeByMetadataName("LanguageExt.ApplicativeExtensions");
        OptionExtensions = types.GetOrCreateTypeByMetadataName("LanguageExt.OptionExtensions");
        UnsafeValueAccessExtensions = types.GetOrCreateTypeByMetadataName("LanguageExt.UnsafeValueAccess.UnsafeValueAccessExtensions");
        AtomMaps = types.Present(s_atomMaps);
        Atoms = [.. AtomMaps, .. types.Present(s_atoms)];
        _results = [.. new[] { Fin, Either, Validation, Try, Option }.OfType<INamedTypeSymbol>(), .. types.Present(s_resultModules)];
        _effects = [.. new[] { IO, IOModule }.OfType<INamedTypeSymbol>(), .. types.Present(s_effectModules)];
        INamedTypeSymbol? lower = types.GetOrCreateTypeByMetadataName("LanguageExt.Lower");
        _narrowings = [.. Methods("As", WellKnownMemberNames.UnaryPlusOperatorName, WellKnownMemberNames.RightShiftOperatorName)
            .Where(method => method.Parameters.Skip(1).All(parameter => Same(parameter.Type, lower)))];
    }

    internal INamespaceSymbol? Root => Prelude?.ContainingNamespace;

    internal INamedTypeSymbol? Prelude { get; }

    internal INamedTypeSymbol? Fin { get; }

    internal INamedTypeSymbol? Validation { get; }

    internal INamedTypeSymbol? Either { get; }

    internal INamedTypeSymbol? Try { get; }

    internal INamedTypeSymbol? Option { get; }

    internal INamedTypeSymbol? Seq { get; }

    internal INamedTypeSymbol? IOModule { get; }

    internal INamedTypeSymbol? IO { get; }

    internal INamedTypeSymbol? Kind { get; }

    internal INamedTypeSymbol? Unit { get; }

    internal INamedTypeSymbol? Error { get; }

    internal INamedTypeSymbol? ManyErrors { get; }

    internal INamedTypeSymbol? ApplicativeExtensions { get; }

    internal INamedTypeSymbol? OptionExtensions { get; }

    internal INamedTypeSymbol? UnsafeValueAccessExtensions { get; }

    internal ImmutableArray<INamedTypeSymbol> AtomMaps { get; }

    internal ImmutableArray<INamedTypeSymbol> Atoms { get; }

    internal static LanguageExtTypes For(Compilation compilation) => Known<LanguageExtTypes>.For(compilation, static types => new(types));

    internal static INamedTypeSymbol? Module(INamedTypeSymbol? carrier) => carrier?.ContainingNamespace.GetTypeMembers(carrier.Name, 0).FirstOrDefault();

    internal ImmutableArray<IMethodSymbol> Methods(params ImmutableArray<string> names) => Root is { } root ? [.. root.GetTypeMembers().SelectMany(type => Members(type, names))] : [];

    internal bool Wrapper(ITypeSymbol? type) => Kind is not null && type is not null && (Same(type, Kind) || type.AllInterfaces.Any(face => Same(face, Kind)));

    internal bool Result(ITypeSymbol? type) => Among(type, _results) || Among(Carrier(type), _results);

    internal bool Effect(ITypeSymbol? type) => Among(type, _effects) || Among(Carrier(type), _effects);

    internal bool Unwrap(IMethodSymbol method)
        => (method.ReducedFrom ?? method).OriginalDefinition is var definition
        && (definition switch {
            { IsExtensionMethod: true, Parameters: [var receiver, ..] } => receiver.Type,
            { IsStatic: false, ContainingType: { IsExtension: true, ExtensionParameter: { } receiver } } => receiver.Type,
            { IsStatic: false } => definition.ContainingType,
            _ => null,
        }) is INamedTypeSymbol { TypeArguments: [.., var element] } carrier
        && Wrapper(carrier) && SymbolEqualityComparer.Default.Equals(definition.ReturnType, element)
        && !(definition.Name is "Flatten" or "flatten" && Same(definition.ReturnType, carrier) && Same(definition.ContainingAssembly, Prelude?.ContainingAssembly))
        && definition.Parameters.Skip(definition.IsExtensionMethod ? 1 : 0).All(static parameter => parameter.IsOptional);

    internal IOperation? Narrowed(IOperation operation)
        => operation switch {
            IInvocationOperation call when Parameterless(call) && Among(call.TargetMethod, _narrowings) => Receiver(call),
            IUnaryOperation { OperatorMethod: { } method } unary when Among(method, _narrowings) => unary.Operand,
            IBinaryOperation { OperatorMethod: { } method } binary when Among(method, _narrowings) => binary.LeftOperand,
            _ => null,
        };

    private ITypeSymbol? Carrier(ITypeSymbol? type) => type is INamedTypeSymbol { TypeArguments: [var carrier, _] } named && Same(named, Kind) ? carrier : null;
}
