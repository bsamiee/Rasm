using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino;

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
                if (found is IInvocationOperation call && AccessedProperty(call) is { } part && actions.TryGetValue(part.Property.OriginalDefinition, out IMethodSymbol? reader)) {
                    string action = reader is not null && !IsSame(reader, call.TargetMethod)
                        && (!IsOneOf(reader, text) || (AccessedProperty(part) is { } note && IsOneOf(note.Property, notes)))
                        ? IsSame(reader.ReturnType, call.TargetMethod.ReturnType)
                            ? $"keep the model from {DisplayName(reader)} in a using scope and project the metadata there"
                            : $"use {DisplayName(reader)} when its failure contract applies, or keep the model in a using scope"
                        : "keep the model in a using scope and project the metadata there";
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.ArchivePart, call.Syntax.GetLocation(), call.Syntax, action));
                }
            }),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SingleUseInstanceRule() : CompilationStartAnalyzer(Descriptors.SingleUseInstance) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> tests = host.Members("O:Grasshopper2.Types.Shapes.Region.ContainsFast");
        ImmutableArray<ISymbol> regions = host.Members(
            "O:Grasshopper2.Types.Shapes.Region.#ctor", "O:Grasshopper2.Types.Shapes.Region.op_Implicit", "O:Grasshopper2.Types.Shapes.Region.CreateFromBrep",
            "O:Grasshopper2.Types.Shapes.Region.CreateFromBreps", "O:Grasshopper2.Types.Shapes.Region.CreateFromCurves");
        ImmutableArray<ISymbol> copies = host.Members("O:Rhino.Display.PostProcessFrameBufferEventArgs.TryCopyFrameBuffer");
        ImmutableArray<ISymbol> frames = host.Members("M:Rhino.Display.VideoWriter.AddFrame(System.Byte[],System.Int32)");
        ImmutableArray<ISymbol> allocators = host.Members("O:System.GC.AllocateArray", "O:System.GC.AllocateUninitializedArray");

        void Recorded(IOperation built, OperationAnalysisContext analysis) {
            ImmutableArray<IOperation> reads = Usages(built);
            ImmutableArray<IMethodSymbol> takers = [.. reads.Select(Taker).OfType<IMethodSymbol>()];
            if (takers.Any(taker => IsOneOf(taker, copies)) && takers.Any(taker => IsOneOf(taker, frames))
                && reads.All(read => !Apart(read, built) && (Taker(read) is { } taker ? IsOneOf(taker, copies) || IsOneOf(taker, frames) : AccessedProperty(read) is not null)))
                analysis.ReportDiagnostic(Diagnostic.Create(
                    Descriptors.SingleUseInstance, built.Syntax.GetLocation(), built.Syntax, "a pixel buffer for one frame", "hold one array across frames"));
        }

        return [
            new AnalyzerAction.MemberReference(tests.IsEmpty ? [] : regions, (built, analysis) => {
                ImmutableArray<IOperation> reads = Usages(built);
                if (reads.Select(Asked).OfType<IInvocationOperation>().ToImmutableArray() is [var test] && IsOneOf(test.TargetMethod, tests)
                    && reads.All(read => Asked(read) == test ? !Apart(read, built) : Compared(read)))
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.SingleUseInstance, NameLocation(test), DisplayName(test.TargetMethod), "a lookup table for one point", "call `Region.Contains`, or hold the region across points"));
            }),
            new AnalyzerAction.Operation(copies.IsEmpty || frames.IsEmpty ? [] : [OperationKind.ArrayCreation], Recorded),
            new AnalyzerAction.MemberReference(copies.IsEmpty || frames.IsEmpty ? [] : allocators, Recorded),
        ];
    }

    private static IMethodSymbol? Taker(IOperation read) => ExplicitParent(read) is IArgumentOperation { Parent: IInvocationOperation call } ? call.TargetMethod : null;

    private static IInvocationOperation? Asked(IOperation read)
        => read.Parent switch {
            IInvocationOperation call when call.Instance == read => call,
            IConditionalAccessOperation { WhenNotNull: IInvocationOperation { Instance: IConditionalAccessInstanceOperation } call } access when access.Operation == read => call,
            _ => null,
        };

    private static bool Compared(IOperation read) => ExplicitParent(read) is IIsPatternOperation or IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals };

    private static bool Apart(IOperation read, IOperation built)
        => read != built && Iterate(read.Parent, static held => held.Parent)
            .TakeWhile(held => !(held is IBlockOperation && held.Syntax.Span.Contains(built.Syntax.Span)))
            .Any(static held => held is ILoopOperation or IAnonymousFunctionOperation or ILocalFunctionOperation);
}
