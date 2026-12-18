using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ArchivePartRule() : CompilationStartAnalyzer(Descriptors.ArchivePart) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> notes = host.Members("P:Rhino.FileIO.File3dmNotes.Notes");
        ImmutableArray<ISymbol> noteReaders = host.Members("M:Rhino.FileIO.File3dm.ReadNotes(System.String)");
        ImmutableDictionary<ISymbol, IMethodSymbol?> readers = (
            from row in new[] {
                (Parts: host.Members("P:Rhino.FileIO.File3dm.Notes"), Readers: noteReaders),
                (Parts: host.Members("P:Rhino.FileIO.File3dm.ArchiveVersion"), Readers: host.Members("M:Rhino.FileIO.File3dm.ReadArchiveVersion(System.String)")),
                (Parts: host.Members("P:Rhino.FileIO.File3dm.EarthAnchorPoint"), Readers: host.Members("M:Rhino.FileIO.File3dm.ReadEarthAnchorPoint(System.String)")),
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

        string Remedy(IInvocationOperation read, IPropertyReferenceOperation part, IMethodSymbol? reader)
            => reader is not null && !IsSame(reader, read.TargetMethod)
                && (!IsOneOf(reader, noteReaders) || (AccessedProperty(part) is { Property: var text } && IsOneOf(text, notes)))
                ? IsSame(reader.ReturnType, read.TargetMethod.ReturnType)
                    ? $"keep the model from {DisplayName(reader)} in a using scope and project the metadata there"
                    : $"use {DisplayName(reader)} when its failure contract applies, or keep the model in a using scope"
                : "keep the model in a using scope and project the metadata there";

        return [
            new AnalyzerAction.MemberReference(
                host.Members("M:Rhino.FileIO.File3dm.Read(System.String)", "M:Rhino.FileIO.File3dm.ReadSettings(System.String)"), (operation, _)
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
        ImmutableArray<ISymbol> regions = host.Members(
            "O:Grasshopper2.Types.Shapes.Region.#ctor", "O:Grasshopper2.Types.Shapes.Region.op_Implicit", "O:Grasshopper2.Types.Shapes.Region.CreateFromBrep",
            "O:Grasshopper2.Types.Shapes.Region.CreateFromBreps", "O:Grasshopper2.Types.Shapes.Region.CreateFromCurves");
        ImmutableArray<ISymbol> frameReaders = host.Members("O:Rhino.Display.PostProcessFrameBufferEventArgs.TryCopyFrameBuffer");
        ImmutableArray<ISymbol> frameWriters = host.Members("M:Rhino.Display.VideoWriter.AddFrame(System.Byte[],System.Int32)");

        IEnumerable<Diagnostic> FrameBuffers(IOperation creation, OperationAnalysisContext _)
            => Usages(creation) is var reads && reads.Select(ArgumentTarget).OfType<IMethodSymbol>().ToImmutableArray() is var targets
                && targets.Any(target => IsOneOf(target, frameReaders)) && targets.Any(target => IsOneOf(target, frameWriters))
                && reads.All(read => !IsRepeated(read, creation)
                    && (ArgumentTarget(read) is { } target ? IsOneOf(target, frameReaders) || IsOneOf(target, frameWriters) : AccessedProperty(read) is not null))
                ? [Diagnostic.Create(Descriptors.SingleUseInstance, creation.Syntax.GetLocation(), creation.Syntax, "a pixel buffer for one frame", "hold one array across frames")]
                : [];

        return [
            new AnalyzerAction.MemberReference(containments.IsEmpty ? [] : regions, (creation, _)
                => Usages(creation) is var reads && reads.Select(InstanceCall).OfType<IInvocationOperation>().ToImmutableArray() is [var test] && IsOneOf(test.TargetMethod, containments)
                    && reads.All(read => InstanceCall(read) == test
                        ? !IsRepeated(read, creation)
                        : ExplicitParent(read) is IIsPatternOperation or IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals })
                    ? [Diagnostic.Create(Descriptors.SingleUseInstance, NameLocation(test), DisplayName(test.TargetMethod),
                        "a lookup table for one point", "call `Region.Contains`, or hold the region across points")]
                    : []),
            .. frameReaders.IsEmpty || frameWriters.IsEmpty ? Array.Empty<AnalyzerAction>() : [
                new AnalyzerAction.Operation([OperationKind.ArrayCreation], FrameBuffers),
                new AnalyzerAction.MemberReference(
                    host.Members($"O:{typeof(GC).FullName}.AllocateArray", $"O:{typeof(GC).FullName}.AllocateUninitializedArray"), FrameBuffers),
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
