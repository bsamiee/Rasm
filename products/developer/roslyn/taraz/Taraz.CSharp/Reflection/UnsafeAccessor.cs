using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;

namespace Taraz.CSharp.Reflection;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MissingAccessorTargetRule() : CompilationStartAnalyzer(Descriptors.MissingAccessorTarget) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        if (host.Type("T:System.Runtime.CompilerServices.UnsafeAccessorAttribute") is not { } accessorAttribute) return [];

        AccessorSignatures signatures = new(host, exact: false);
        Lazy<INamedTypeSymbol?> referenceAssembly = new(() => host.AllMetadata.GetTypeByMetadataName(typeof(ReferenceAssemblyAttribute).FullName));
        ImmutableArray<(object? Value, string Description, bool IsStatic, bool IsField, string? MemberName)> kinds = [
            .. from row in new (string Field, string Description, bool IsStatic, bool IsField, string? MemberName)[] {
                   ("Constructor", "constructor", false, false, WellKnownMemberNames.InstanceConstructorName),
                   ("Method", "instance method", false, false, null), ("StaticMethod", "static method", true, false, null),
                   ("Field", "instance field", false, true, null), ("StaticField", "static field", true, true, null),
               }
               from field in host.Members($"F:System.Runtime.CompilerServices.UnsafeAccessorKind.{row.Field}").OfType<IFieldSymbol>()
               select (field.ConstantValue, row.Description, row.IsStatic, row.IsField, row.MemberName),
        ];

        bool OmitsPrivateMembers(INamedTypeSymbol type) => !IsInSource(type) && FindAttribute(type.ContainingAssembly, referenceAssembly.Value) is not null;

        return [
            new AnalyzerAction.Symbol([SymbolKind.Method], (symbol, _)
                => symbol is IMethodSymbol { IsExtern: true } accessor && FindAttribute(accessor, accessorAttribute) is { ConstructorArguments: [{ Value: var value }] } attribute
                    && kinds.FirstOrDefault(row => Equals(row.Value, value)) is { Description: { } description } kind
                    && signatures.TypeOf(accessor) is var result
                    && signatures.Parameters(accessor) is var parameters
                    && host.WithPrivateMembers(kind.MemberName is null ? parameters.FirstOrDefault().Type : result) is { } type
                    && !OmitsPrivateMembers(type) && signatures.Name(accessor, attribute) is var name
                    && !type.GetMembers(kind.MemberName ?? name)
                        .Any(member => member.IsStatic == kind.IsStatic && (member is IMethodSymbol) != kind.IsField
                            && signatures.Matches(member, accessor, parameters, result))
                        ? [
                            Diagnostic.Create(
                                Descriptors.MissingAccessorTarget, accessor.Locations[0], accessor.Name, description, kind.MemberName is null ? name : type.Name,
                                type.ToDisplayString(s_displayFormat), $"{type.ContainingAssembly.Identity.Name} {type.ContainingAssembly.Identity.Version}"),
                        ]
                        : []),
        ];
    }
}
