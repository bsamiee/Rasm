using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ArchivePartRule() : CompilationStartAnalyzer(Descriptors.ArchivePart) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        if (host.Type("T:Rhino.FileIO.File3dm") is null) return [];

        ImmutableArray<ISymbol> notes = host.Members("P:Rhino.FileIO.File3dmNotes.Notes");
        ImmutableArray<ISymbol> noteReaders = host.Members("M:Rhino.FileIO.File3dm.ReadNotes(System.String)");
        ImmutableDictionary<ISymbol, IMethodSymbol?> readers = (
            from row in new[] {
                (Parts: host.Members("P:Rhino.FileIO.File3dm.Notes"), Readers: noteReaders),
                (Parts: host.Members("P:Rhino.FileIO.File3dm.ArchiveVersion"), Readers: host.Members("M:Rhino.FileIO.File3dm.ReadArchiveVersion(System.String)")),
                (Parts: host.Members("P:Rhino.FileIO.File3dm.EarthAnchorPoint"), Readers: host.Members("M:Rhino.FileIO.File3dm.ReadEarthAnchorPoint(System.String)")),
                (Parts: host.Members("P:Rhino.FileIO.File3dm.AllDimStyles", "P:Rhino.FileIO.File3dm.DimStyles"),
                    Readers: host.Members("M:Rhino.FileIO.File3dm.ReadDimensionStyles(System.String)")),
                (Parts: host.Members("P:Rhino.FileIO.File3dm.Settings", "P:Rhino.FileIO.File3dm.StartSectionComments"),
                    Readers: host.Members("M:Rhino.FileIO.File3dm.ReadSettings(System.String)")),
                (Parts: host.Members("P:Rhino.FileIO.File3dm.ApplicationName", "P:Rhino.FileIO.File3dm.ApplicationUrl", "P:Rhino.FileIO.File3dm.ApplicationDetails"),
                    Readers: host.Members("O:Rhino.FileIO.File3dm.ReadApplicationData")),
                (Parts: host.Members("P:Rhino.FileIO.File3dm.CreatedBy", "P:Rhino.FileIO.File3dm.LastEditedBy", "P:Rhino.FileIO.File3dm.Created",
                    "P:Rhino.FileIO.File3dm.LastEdited", "P:Rhino.FileIO.File3dm.Revision"), Readers: host.Members("O:Rhino.FileIO.File3dm.ReadRevisionHistory")),
            }
            from part in row.Parts
            select (Part: part, Reader: row.Readers.OfType<IMethodSymbol>().FirstOrDefault()))
            .ToImmutableDictionary(static row => row.Part, static IMethodSymbol? (row) => row.Reader, SymbolEqualityComparer.Default);
        if (readers.IsEmpty) return [];

        string Remedy(IInvocationOperation read, IPropertyReferenceOperation part, IMethodSymbol? reader)
            => (reader, IsSame(reader, read.TargetMethod), IsOneOf(reader, noteReaders) && !(AccessedProperty(part) is { Property: var text } && IsOneOf(text, notes))) switch {
                ( { } dedicated, false, false) when IsSame(dedicated.ReturnType, read.TargetMethod.ReturnType)
                    => $"keep the model from {DisplayName(dedicated)} in a using scope and project the metadata there",
                ( { } dedicated, false, false)
                    => $"use {DisplayName(dedicated)} when its failure contract applies, or keep the model in a using scope",
                _ => "keep the model in a using scope and project the metadata there",
            };

        return [
            new AnalyzerAction.MemberReference(
                host.Members("O:Rhino.FileIO.File3dm.Read", "O:Rhino.FileIO.File3dm.ReadWithLog", "M:Rhino.FileIO.File3dm.ReadSettings(System.String)"), (operation, _)
                    => operation is IInvocationOperation read && AccessedProperty(read) is { } part && readers.TryGetValue(part.Property.OriginalDefinition, out IMethodSymbol? reader)
                        ? [Diagnostic.Create(Descriptors.ArchivePart, read.Syntax.GetLocation(), read.Syntax, Remedy(read, part, reader))]
                        : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SingleUseInstanceRule() : CompilationStartAnalyzer(Descriptors.SingleUseInstance) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> containments = host.Members("O:Grasshopper2.Types.Shapes.Region.ContainsFast");
        ImmutableArray<ISymbol> regions = containments.IsEmpty
            ? []
            : host.Members(
                "O:Grasshopper2.Types.Shapes.Region.#ctor", "O:Grasshopper2.Types.Shapes.Region.op_Implicit", "O:Grasshopper2.Types.Shapes.Region.CreateFromBrep",
                "O:Grasshopper2.Types.Shapes.Region.CreateFromBreps", "O:Grasshopper2.Types.Shapes.Region.CreateFromCurves");
        ImmutableArray<ISymbol> frameReaders = host.Members("O:Rhino.Display.PostProcessFrameBufferEventArgs.TryCopyFrameBuffer");
        ImmutableArray<ISymbol> frameWriters = frameReaders.IsEmpty ? [] : host.Members("M:Rhino.Display.VideoWriter.AddFrame(System.Byte[],System.Int32)");
        ImmutableArray<ISymbol> allocators = frameWriters.IsEmpty
            ? []
            : host.Members($"O:{typeof(GC).FullName}.AllocateArray", $"O:{typeof(GC).FullName}.AllocateUninitializedArray");

        bool IsSingleUseRegion(IInvocationOperation test, OperationAnalysisContext analysis) {
            if (test.Instance is not { } instance) return false;

            IOperation receiver = SkipConversions(instance is IConditionalAccessInstanceOperation
                ? FirstAncestor<IConditionalAccessOperation>(instance, access => access.WhenNotNull.DescendantsAndSelf().Contains(instance))?.Operation ?? instance
                : instance);
            return IsOneOf(TargetSymbol(receiver), regions)
                || (Variable(receiver) is not null
                && host.Flow(test, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(receiver) is [var creation]
                && IsOneOf(TargetSymbol(creation), regions)
                && Usages(creation) is var reads
                && reads.Select(InstanceCall).OfType<IInvocationOperation>().ToImmutableArray() is [var only] && only == test
                && reads.All(read => (InstanceCall(read) == test && !IsRepeated(read, creation))
                    || (InstanceCall(read) is null && ExplicitParent(read) is IIsPatternOperation or IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals })));
        }

        return [
            .. containments.IsEmpty || regions.IsEmpty ? Array.Empty<AnalyzerAction>() : [
                new AnalyzerAction.MemberReference(containments, (operation, analysis)
                    => operation is IInvocationOperation test && IsSingleUseRegion(test, analysis)
                        ? [Diagnostic.Create(Descriptors.SingleUseInstance, NameLocation(test), DisplayName(test.TargetMethod),
                            "a lookup table for one point", "call `Region.Contains`, or hold the region across points")]
                        : []),
            ],
            .. frameWriters.IsEmpty ? Array.Empty<AnalyzerAction>() : [
                new AnalyzerAction.MemberReference(frameWriters, (operation, analysis)
                    => operation is IInvocationOperation write && Argument(write, 0) is { } buffer
                        && host.Flow(write, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(buffer) is [var creation]
                        && (creation is IArrayCreationOperation || IsOneOf(TargetSymbol(creation), allocators))
                        && Usages(creation) is var reads
                        && reads.FirstOrDefault(read => IsOneOf(ArgumentTarget(read), frameWriters)) is { } firstWrite
                        && ExplicitParent(firstWrite) is IArgumentOperation { Parent: var writeCall } && writeCall == write
                        && reads.Any(read => IsOneOf(ArgumentTarget(read), frameReaders))
                        && reads.All(read => !IsRepeated(read, creation)
                            && ((ArgumentTarget(read) is null && AccessedProperty(read) is not null)
                                || IsOneOf(ArgumentTarget(read), frameReaders)
                                || IsOneOf(ArgumentTarget(read), frameWriters)))
                        ? [Diagnostic.Create(Descriptors.SingleUseInstance, creation.Syntax.GetLocation(), creation.Syntax, "a pixel buffer for one frame", "hold one array across frames")]
                        : []),
            ],
        ];
    }

    private static IMethodSymbol? ArgumentTarget(IOperation read) => ExplicitParent(read) is IArgumentOperation { Parent: IInvocationOperation call } ? call.TargetMethod : null;

    private static IInvocationOperation? InstanceCall(IOperation read)
        => read.Parent switch {
            IInvocationOperation call when call.Instance == read => call,
            IConditionalAccessOperation { WhenNotNull: IInvocationOperation { Instance: IConditionalAccessInstanceOperation } call } access when access.Operation == read => call,
            _ => null,
        };

    private static bool IsRepeated(IOperation read, IOperation creation)
        => read != creation && Iterate(read.Parent, static child => child.Parent)
            .TakeWhile(ancestor => !(ancestor is IBlockOperation && ancestor.Syntax.Span.Contains(creation.Syntax.Span)))
            .Any(static ancestor => ancestor is ILoopOperation or IAnonymousFunctionOperation or ILocalFunctionOperation);
}
