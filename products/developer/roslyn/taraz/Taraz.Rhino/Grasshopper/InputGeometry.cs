using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.RhinoCommon;

namespace Taraz.Rhino.Grasshopper;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MutatedInputRule() : CompilationStartAnalyzer(Descriptors.MutatedInput) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        GrasshopperSymbols grasshopper = host.Table(static host => new GrasshopperSymbols(host));
        RhinoCommonSymbols rhino = host.Table(static host => new RhinoCommonSymbols(host));
        if (grasshopper.DataAccess is null || rhino.Geometry is not { } geometry) return [];

        ImmutableHashSet<ISymbol> reads = [with(DeclarationComparer.s_shared), .. grasshopper.Accesses.SelectMany(static row => row.Reads)];
        ImmutableArray<ISymbol> morphs = host.Members("O:Grasshopper2.Types.Shapes.Deform.ToMorph");
        INamedTypeSymbol? morph = host.Type("T:Rhino.Geometry.SpaceMorph");
        ImmutableArray<ISymbol> copyingLists = host.Members("T:Rhino.Geometry.Collections.BrepCurveList", "T:Rhino.Geometry.Collections.BrepSurfaceList");
        ImmutableArray<ISymbol> directBrepLists = host.Members("T:Rhino.Geometry.Collections.BrepEdgeList", "T:Rhino.Geometry.Collections.BrepTrimList");
        ImmutableArray<ISymbol> elements = host.Members("P:Rhino.Geometry.Collections.BrepFaceList.Item(System.Int32)",
            "P:Rhino.Geometry.Collections.BrepLoopList.Item(System.Int32)", "P:Rhino.Geometry.Collections.BrepVertexList.Item(System.Int32)");
        ImmutableArray<ISymbol> directBrepElements = host.Members(
            "P:Rhino.Geometry.Collections.BrepEdgeList.Item(System.Int32)", "P:Rhino.Geometry.Collections.BrepTrimList.Item(System.Int32)");
        ImmutableArray<ISymbol> directBrepMethods = host.Members(
            "O:Rhino.Geometry.BrepTrim.SetTolerances", "O:Rhino.Geometry.BrepTrim.SetTrimCurve", "O:Rhino.Geometry.BrepEdge.SetEdgeCurve");
        ImmutableArray<ISymbol> directBrepEdits = [.. directBrepMethods, .. host.Members("P:Rhino.Geometry.BrepTrim.TrimType", "P:Rhino.Geometry.BrepTrim.IsoStatus")];
        ImmutableHashSet<ISymbol> views = [
            with(DeclarationComparer.s_shared),
            .. host.Members([
                "O:Grasshopper2.Data.IPear.Item", "O:Grasshopper2.Data.Pear`1.Item", "P:Grasshopper2.Data.ITwig.Item(System.Int32)", "P:Grasshopper2.Data.Twig`1.Item(System.Int32)",
                .. from twig in ImmutableArray.Create("ITwig", "Twig`1")
                   from view in ImmutableArray.Create("Items", "NonNullItems", "Pears", "NonNullPears")
                   select $"P:Grasshopper2.Data.{twig}.{view}",
                "O:Grasshopper2.Data.ITwig.ItemAt", "O:Grasshopper2.Data.ITwig.ToPearArray", "O:Grasshopper2.Data.Twig`1.ItemAt",
                "O:Grasshopper2.Data.Twig`1.ToItemArray", "O:Grasshopper2.Data.Twig`1.ToPearArray",
            ]),
            .. grasshopper.TreeProperties("Twigs", "Items", "Pears", "AllTwigs", "AllItems", "NonNullItems", "AllPears", "NonNullPears"),
            .. from accessor in host.Members(
                   "T:Grasshopper2.Data.ITwigAccessor", "T:Grasshopper2.Data.ITwigAccessor`1",
                   "T:Grasshopper2.Data.IItemAccessor", "T:Grasshopper2.Data.IItemAccessor`1",
                   "T:Grasshopper2.Data.IPearAccessor", "T:Grasshopper2.Data.IPearAccessor`1").OfType<INamedTypeSymbol>()
               from indexer in accessor.GetMembers(WellKnownMemberNames.Indexer)
               select indexer,
        ];

        return [
            new AnalyzerAction.MemberReference([.. rhino.Edits.Geometry, .. directBrepMethods], (operation, analysis)
                => operation is IInvocationOperation { Instance: { } receiver } ? Mutation(operation, receiver, analysis) : []),
            new AnalyzerAction.Operation([OperationKind.PropertyReference], (operation, analysis)
                => operation is IPropertyReferenceOperation { Instance: { } receiver, Property: var property } && InAssemblyOf(property, geometry) && IsWrite(operation)
                    && (InheritsFrom(receiver.Type, geometry) || rhino.Edits.Components.Contains(property.ContainingType) || InheritsFrom(receiver.Type, morph))
                        ? Mutation(operation, receiver, analysis)
                        : []),
        ];

        IEnumerable<Diagnostic> Mutation(IOperation operation, IOperation receiver, OperationAnalysisContext analysis) {
            DataFlow flow = host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken);
            bool editsBrepDirect = IsOneOf(TargetSymbol(operation), directBrepEdits);
            return flow.ReachingDefinitions(receiver, step => Container(step, flow, editsBrepDirect)).Select(origin => origin switch {
                IArgumentOperation { Parameter.RefKind: RefKind.Out, Parent: IInvocationOperation { TargetMethod: var read } } when HasContract(read, reads) => read,
                IInvocationOperation { TargetMethod: var conversion } when IsOneOf(conversion, morphs) => conversion,
                _ => null,
            }).OfType<IMethodSymbol>().Take(1).Select(source => Diagnostic.Create(Descriptors.MutatedInput, NameLocation(operation), TargetSymbol(operation) switch {
                IPropertySymbol { IsIndexer: true } indexer => indexer.ContainingType.Name,
                var member => member?.Name,
            }, source.Name));
        }

        IOperation? Container(IOperation value, DataFlow flow, bool editsBrepDirect)
            => value switch {
                IVariableDeclaratorOperation { Parent: IForEachLoopOperation { Collection: var items } }
                    when !IsOneOf(SkipConversions(items).Type, copyingLists) && (editsBrepDirect || !IsOneOf(SkipConversions(items).Type, directBrepLists)) => items,
                IArrayElementReferenceOperation { ArrayReference: var items } when flow.Before(value, step => step is ISimpleAssignmentOperation { Target: var target }
                    && target != value && OperationShape.Equivalent(target, value)) is var (assignments, isFromEntry)
                    => isFromEntry ? items : assignments is [ISimpleAssignmentOperation { Value: var element }] ? element : null,
                IPropertyReferenceOperation { Instance: { } items, Property: var property }
                    when rhino.Edits.Components.Contains(property.Type) || IsOneOf(property, elements)
                        || (editsBrepDirect && IsOneOf(property, directBrepElements)) || HasContract(property, views) => items,
                IInvocationOperation { Instance: { } items, TargetMethod: var method } when HasContract(method, views) => items,
                _ => null,
            };

        static bool HasContract(ISymbol member, ImmutableHashSet<ISymbol> contracts) => OverriddenOrImplementedMembers(member).Any(contracts.Contains);
    }
}
