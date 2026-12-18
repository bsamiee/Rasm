using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino.RhinoCommon;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class LocationBeforeTwoPointRule() : CompilationStartAnalyzer(Descriptors.LocationBeforeTwoPoint) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static held => new RhinoCommonSymbols(held));
        bool Unrestored(DataFlow flow, IInvocationOperation projection, IOperation camera) {
            bool Locates(IOperation held)
                => held is IInvocationOperation { Instance: { } aimed } call && Among(call.TargetMethod, sdk.CameraLocations)
                && flow.SameOrigin(camera, aimed, property => Among(property, sdk.MainViewport));

            return flow.Before(projection, Locates) is ( { IsEmpty: false }, false) && flow.Exits(projection, Locates);
        }

        return [
            new AnalyzerAction.MemberReference(sdk.TwoPointProjections, (found, analysis) => {
                if (found is IInvocationOperation { Instance: { } camera } projection
                    && Unrestored(host.Flow(projection, analysis.GetControlFlowGraph(), analysis.CancellationToken), projection, camera))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.LocationBeforeTwoPoint, projection.Syntax.GetLocation(), camera.Syntax));
            }),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class StaleComponentIndexRule() : CompilationStartAnalyzer(Descriptors.StaleComponentIndex) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? brep = host.Type("T:Rhino.Geometry.Brep");
        ImmutableArray<ISymbol> indexes = host.Members(
            "P:Rhino.Geometry.BrepFace.FaceIndex", "P:Rhino.Geometry.BrepEdge.EdgeIndex", "P:Rhino.Geometry.BrepVertex.VertexIndex",
            "P:Rhino.Geometry.BrepTrim.TrimIndex", "P:Rhino.Geometry.BrepLoop.LoopIndex", "M:Rhino.DocObjects.Tables.NamedViewTable.FindByName(System.String)");
        ImmutableArray<ISymbol> removals = host.Members("O:Rhino.DocObjects.Tables.NamedViewTable.Delete");
        ImmutableHashSet<ISymbol> merges = [
            with(SymbolEqualityComparer.Default),
            .. host.Members("O:Rhino.Geometry.Brep.MergeCoplanarFaces", "O:Rhino.Geometry.Brep.MergeCylindricalFaces"),
        ];
        ImmutableHashSet<ISymbol> topology = [
            with(SymbolEqualityComparer.Default),
            .. host.Members("O:Rhino.Geometry.Brep.Compact", "O:Rhino.Geometry.Brep.PrepareForBooleans"),
            .. merges,
        ];
        ImmutableDictionary<ISymbol, int> optional = (
            from row in new[] {
                (Member: "M:Rhino.Geometry.Brep.JoinEdges(System.Int32,System.Int32,System.Double,System.Boolean)", Compact: 3),
                (Member: "M:Rhino.Geometry.Collections.BrepFaceList.SplitKinkyFaces(System.Double,System.Boolean)", Compact: 1),
            }
            from member in host.Members(row.Member)
            select (member, row.Compact)).ToImmutableDictionary(static row => row.member, static row => row.Compact, SymbolEqualityComparer.Default);

        IOperation? BrepOf(DataFlow flow, IOperation receiver)
            => flow.ReachingDefinitions(receiver) switch {
                [var owner] when Same(owner.Type, brep) => owner,
                [IPropertyReferenceOperation { Instance: { } owner }] when Same(owner.Type, brep) => owner,
                _ => null,
            };

        (IOperation Collection, IOperation? Brep)? Collection(DataFlow flow, IOperation source)
            => source switch {
                IInvocationOperation { Instance: { } table } => (table, null),
                IPropertyReferenceOperation { Instance: { } component }
                    when flow.ReachingDefinitions(component) is [IPropertyReferenceOperation { Property.IsIndexer: true, Instance: { } list }]
                    && BrepOf(flow, list) is { } owner => (list, owner),
                _ => null,
            };

        bool Invalidates(DataFlow flow, IOperation read, IOperation source, IOperation collection, IOperation? owner, IInvocationOperation edit) {
            ISymbol member = Declaration(edit.TargetMethod);
            return edit.Instance is { } receiver
                && (owner is null
                    ? Among(member, removals) && DataFlow.SameIdentity(flow.Identity(collection), flow.Identity(receiver))
                    : (topology.Contains(member) || (optional.TryGetValue(member, out int compact)
                        && Argument(edit, compact) is { ConstantValue: not { HasValue: true, Value: false } }))
                        && BrepOf(flow, receiver) is { } edited && DataFlow.SameIdentity(flow.Identity(owner), flow.Identity(edited)))
                && flow.Reaches(source, edit, static _ => false) && flow.Reaches(edit, read, held => held.Syntax == source.Syntax)
                && (!(merges.Contains(member) || Among(member, removals))
                    || !flow.Guarded(read, (condition, outcome) => !outcome && flow.ReachingDefinitions(condition).Any(origin => origin.Syntax == edit.Syntax)));
        }

        return indexes.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference(indexes, (found, analysis) => {
                if (found is IPropertyReferenceOperation or IInvocationOperation
                    && host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && Collection(flow, found) is (var collection, var owner)
                    && flow.Identity(collection) is { IsEmpty: false } identity)
                    foreach (Diagnostic finding in
                        from value in flow.Copies(found)
                        from use in Consumer(value) is IArgumentOperation { Parent: IPropertyReferenceOperation {
                            Property.IsIndexer: true, Instance: { } list,
                        } read }
                            && DataFlow.SameIdentity(identity, flow.Identity(list))
                            && flow.ReachingDefinitions(value) is [var held] && held.Syntax == found.Syntax
                                ? new[] { (Read: read, Owner: owner is null ? list : BrepOf(flow, list) ?? list) }
                                : []
                        from edit in flow.Before(use.Read, candidate => candidate is IInvocationOperation mutation
                            && Invalidates(flow, use.Read, found, collection, owner, mutation)).Nearest.OfType<IInvocationOperation>().Take(1)
                        select Diagnostic.Create(
                            Descriptors.StaleComponentIndex, value.Syntax.GetLocation(), value.Syntax, Label(edit.TargetMethod), use.Owner.Syntax))
                        analysis.ReportDiagnostic(finding);
            }),
        ];
    }
}
