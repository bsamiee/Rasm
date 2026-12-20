using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ArchiveRule() : CompilationStartAnalyzer(Descriptors.ArchivePart, Descriptors.UnpassedOptions) {
    private static readonly ImmutableArray<(string Reader, ImmutableArray<string> Properties)> s_parts = [
        ("ReadNotes", ["Notes"]),
        ("ReadArchiveVersion", ["ArchiveVersion"]),
        ("ReadEarthAnchorPoint", ["EarthAnchorPoint"]),
        ("ReadDimensionStyles", ["AllDimStyles", "DimStyles"]),
        ("ReadSettings", ["Settings", "StartSectionComments"]),
        ("ReadApplicationData", ["ApplicationName", "ApplicationUrl", "ApplicationDetails"]),
        ("ReadRevisionHistory", ["CreatedBy", "LastEditedBy", "Created", "LastEdited", "Revision"]),
    ];

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        if (host.Type("T:Rhino.FileIO.File3dm") is not { } archive) return [];

        ImmutableArray<ISymbol> notes = host.Members("P:Rhino.FileIO.File3dmNotes.Notes");
        ImmutableArray<IMethodSymbol> noteReaders = GetMethods(archive, "ReadNotes");
        ImmutableDictionary<ISymbol, IMethodSymbol?> readers = (
            from row in s_parts
            let reader = GetMethods(archive, row.Reader).FirstOrDefault(static method => method.Parameters is [{ Type.SpecialType: SpecialType.System_String }, ..])
            from property in row.Properties.SelectMany(name => archive.GetMembers(name)).OfType<IPropertySymbol>()
            select (Property: OriginalDeclaration(property), Reader: reader))
            .ToImmutableDictionary(static row => row.Property, static IMethodSymbol? (row) => row.Reader, SymbolEqualityComparer.Default);
        INamedTypeSymbol? dictionary = host.Type("T:Rhino.Collections.ArchivableDictionary");
        ImmutableArray<ISymbol> constructors = [
            .. from type in archive.ContainingNamespace.GetTypeMembers()
               where GetMethods(type, "ToDictionary").Any(method => method is { IsStatic: false, Parameters.IsEmpty: true } && IsSame(method.ReturnType, dictionary))
               from constructor in type.InstanceConstructors
               select constructor,
        ];

        string Remedy(IInvocationOperation read, IPropertyReferenceOperation part, IMethodSymbol? reader)
            => (reader, IsSame(reader, read.TargetMethod), IsOneOf(reader, noteReaders) && !(AccessedProperty(part) is { Property: var text } && IsOneOf(text, notes))) switch {
                ( { } dedicated, false, false) when IsSame(dedicated.ReturnType, read.TargetMethod.ReturnType)
                    => $"keep the model from {DisplayName(dedicated)} in a using scope and project the metadata there",
                ( { } dedicated, false, false)
                    => $"use {DisplayName(dedicated)} when its failure contract applies, or keep the model in a using scope",
                _ => "keep the model in a using scope and project the metadata there",
            };

        return [
            new AnalyzerAction.MemberReference([.. GetMethods(archive, "Read", "ReadWithLog", "ReadSettings")], (operation, _)
                => operation is IInvocationOperation read && AccessedProperty(read) is { } part && readers.TryGetValue(part.Property.OriginalDefinition, out IMethodSymbol? reader)
                    ? [Diagnostic.Create(Descriptors.ArchivePart, read.Syntax.GetLocation(), read.Syntax, Remedy(read, part, reader))]
                    : []),
            new AnalyzerAction.MemberReference(constructors, (operation, _)
                => operation is IObjectCreationOperation creation
                    && ExplicitParent(creation) is IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol: var options } declaration }
                    && Usages(creation) is var uses && (!uses.IsEmpty || creation.Initializer is { Initializers.IsEmpty: false })
                    && uses.All(static use => use.Parent is IMemberReferenceOperation member && member.Instance == use && IsWrite(member))
                    ? [Diagnostic.Create(Descriptors.UnpassedOptions, declaration.Syntax.GetLocation(), options.Name)]
                    : []),
        ];
    }
}
