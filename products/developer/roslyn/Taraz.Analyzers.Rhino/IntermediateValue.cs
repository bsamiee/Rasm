using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ArchivePartRule() : CompilationStartAnalyzer(Descriptors.ArchivePart) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> readers = host.Members("M:Rhino.FileIO.File3dm.Read(System.String)", "M:Rhino.FileIO.File3dm.ReadSettings(System.String)");
        ImmutableArray<ISymbol> notes = host.Members("P:Rhino.FileIO.File3dmNotes.Notes");
        ImmutableArray<ISymbol> text = host.Members("M:Rhino.FileIO.File3dm.ReadNotes(System.String)");
        ImmutableDictionary<ISymbol, IMethodSymbol?> actions = (
            from row in new[] {
                (Members: host.Members("P:Rhino.FileIO.File3dm.Notes"), Readers: text),
                (Members: host.Members("P:Rhino.FileIO.File3dm.ArchiveVersion"), Readers: host.Members("M:Rhino.FileIO.File3dm.ReadArchiveVersion(System.String)")),
                (Members: host.Members("P:Rhino.FileIO.File3dm.EarthAnchorPoint"), Readers: host.Members("M:Rhino.FileIO.File3dm.ReadEarthAnchorPoint(System.String)")),
                (Members: host.Members("P:Rhino.FileIO.File3dm.Settings", "P:Rhino.FileIO.File3dm.StartSectionComments"),
                    Readers: host.Members("M:Rhino.FileIO.File3dm.ReadSettings(System.String)")),
                (Members: host.Members("P:Rhino.FileIO.File3dm.ApplicationName", "P:Rhino.FileIO.File3dm.ApplicationUrl", "P:Rhino.FileIO.File3dm.ApplicationDetails"),
                    Readers: host.Members("O:Rhino.FileIO.File3dm.ReadApplicationData")),
                (Members: host.Members("P:Rhino.FileIO.File3dm.CreatedBy", "P:Rhino.FileIO.File3dm.LastEditedBy", "P:Rhino.FileIO.File3dm.Created",
                    "P:Rhino.FileIO.File3dm.LastEdited", "P:Rhino.FileIO.File3dm.Revision"), Readers: host.Members("O:Rhino.FileIO.File3dm.ReadRevisionHistory")),
            }
            from member in row.Members
            select (member, Reader: row.Readers.OfType<IMethodSymbol>().FirstOrDefault()))
            .ToImmutableDictionary(static row => row.member, static IMethodSymbol? (row) => row.Reader, SymbolEqualityComparer.Default);

        return [
            new AnalyzerAction.MemberReference(readers, (found, analysis) => {
                if (found is not IInvocationOperation call) return;
                IPropertyReferenceOperation? part = Consumer(call) switch {
                    IPropertyReferenceOperation { Instance: { } instance } read when Stripped(instance) == call => read,
                    IConditionalAccessOperation { Operation: var instance, WhenNotNull: var body } when Stripped(instance) == call
                        => body.DescendantsAndSelf().OfType<IPropertyReferenceOperation>()
                            .FirstOrDefault(static read => read.Instance is IConditionalAccessInstanceOperation),
                    _ => null,
                };
                if (part is not null && actions.TryGetValue(part.Property.OriginalDefinition, out IMethodSymbol? reader)) {
                    string action = reader is not null && !Same(reader, call.TargetMethod)
                        && (!Among(reader, text) || (Consumer(part) is IPropertyReferenceOperation note && Among(note.Property, notes)))
                        ? Same(reader.ReturnType, call.TargetMethod.ReturnType)
                            ? $"keep the model from {Label(reader)} in a using scope and project the metadata there"
                            : $"use {Label(reader)} when its failure contract applies, or keep the model in a using scope"
                        : "keep the model in a using scope and project the metadata there";
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.ArchivePart, call.Syntax.GetLocation(), call.Syntax, action));
                }
            }),
        ];
    }
}
