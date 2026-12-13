using System.Collections.Immutable;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UuidNamespaceAnalyzer() : RuleAnalyzer(Descriptors.s_uuidNamespace) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        INamedTypeSymbol? guid = types.Resolved(typeof(Guid));
        INamedTypeSymbol? uuid = types.GetOrCreateTypeByMetadataName("UUIDNext.Uuid");
        INamedTypeSymbol? names = uuid?.GetTypeMembers("Namespace").SingleOrDefault();
        IMethodSymbol? create = Members(uuid, "NewNameBased").SingleOrDefault(method => method.Parameters is [var owner, { Type.SpecialType: SpecialType.System_String }] && Same(owner.Type, guid));
        ImmutableArray<IMethodSymbol> parse = [.. Members(guid, nameof(Guid.Parse), nameof(Guid.ParseExact)).Where(static method =>
            method.Parameters is [{ Type.SpecialType: SpecialType.System_String }] or [{ Type.SpecialType: SpecialType.System_String }, { Type.SpecialType: SpecialType.System_String }])];
        IMethodSymbol? construct = guid?.InstanceConstructors.SingleOrDefault(static method => method.Parameters is [{ Type.SpecialType: SpecialType.System_String }]);
        (Guid Id, string Field)[] iana = [
            (new(0x6ba7b810, 0x9dad, 0x11d1, 0x80, 0xb4, 0x0, 0xc0, 0x4f, 0xd4, 0x30, 0xc8), "DNS"),
            (new(0x6ba7b811, 0x9dad, 0x11d1, 0x80, 0xb4, 0x0, 0xc0, 0x4f, 0xd4, 0x30, 0xc8), "URL"),
            (new(0x6ba7b812, 0x9dad, 0x11d1, 0x80, 0xb4, 0x0, 0xc0, 0x4f, 0xd4, 0x30, 0xc8), "OID"),
            (new(0x6ba7b814, 0x9dad, 0x11d1, 0x80, 0xb4, 0x0, 0xc0, 0x4f, 0xd4, 0x30, 0xc8), "X500"),
            (new(0x47fbdabb, 0xf2e4, 0x55f0, 0xbb, 0x39, 0x36, 0x20, 0xc2, 0xf6, 0xdf, 0x4e), "CBOR_PEN"),
        ];
        ImmutableDictionary<Guid, string> canonical = iana.Where(held => names?.GetMembers(held.Field)
            .OfType<IFieldSymbol>().Any(field => field is { IsStatic: true, IsReadOnly: true, DeclaredAccessibility: Accessibility.Public } && Same(field.Type, guid)) is true)
            .ToImmutableDictionary(static held => held.Id, static held => held.Field);
        return create is null || names is null || Sourced(create) || !string.Equals(create.ContainingAssembly.Identity.Name, "UUIDNext", StringComparison.Ordinal) || canonical.IsEmpty
            ? []
            : [new Rule.Operations<IInvocationOperation>([OperationKind.Invocation], (call, _) =>
                Same(call.TargetMethod, create) && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 0)?.Value is { } supplied
                && Namespace(Stripped(supplied)) is { } id && canonical.TryGetValue(id, out string? member)
                    ? [Diagnostic.Create(Descriptors.s_uuidNamespace, supplied.Syntax.GetLocation(), uuid!.Name, names.Name, member)]
                    : [])];

        Guid? Namespace(IOperation value)
            => value switch {
                IObjectCreationOperation { Arguments: [{ Value.ConstantValue.Value: string text }] } construction
                    when Same(construction.Constructor, construct) && Guid.TryParse(text, out Guid id) => id,
                IObjectCreationOperation { Type: { } type, Arguments: { Length: 11 } args }
                    when Same(type, guid) && args.OrderBy(static argument => argument.Parameter?.Ordinal)
                        .Select(static argument => argument.Value.ConstantValue.Value).ToImmutableArray()
                        is [(int or uint) and var a, (short or ushort) and var b, (short or ushort) and var c,
                            byte d, byte e, byte f, byte g, byte h, byte i, byte j, byte k] =>
                    new(a is uint first ? first : unchecked((uint)(int)a),
                        b is ushort second ? second : unchecked((ushort)(short)b),
                        c is ushort third ? third : unchecked((ushort)(short)c),
                        d, e, f, g, h, i, j, k),
                IInvocationOperation { Arguments: [{ Value.ConstantValue.Value: string text }] } call
                    when Among(call.TargetMethod, parse) && Guid.TryParse(text, out Guid id) => id,
                IInvocationOperation { Arguments: var args } call
                    when args.Length is 2 && Among(call.TargetMethod, parse)
                        && args.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 0)?.Value.ConstantValue.Value is string text
                        && args.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 1)?.Value.ConstantValue.Value is string format
                        && Guid.TryParseExact(text, format, out Guid id) => id,
                _ => null,
            };
    }
}
