using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.RhinoCommon;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class InvalidatedValueRule() : CompilationStartAnalyzer(Descriptors.LocationBeforeTwoPoint, Descriptors.StaleComponentIndex) {
    private static readonly ImmutableArray<string> s_brepCompactions = [
        "O:Rhino.Geometry.Brep.Compact", "O:Rhino.Geometry.Brep.MergeCoplanarFaces", "O:Rhino.Geometry.Brep.MergeCylindricalFaces", "O:Rhino.Geometry.Brep.PrepareForBooleans",
        "O:Rhino.Geometry.Collections.BrepFaceList.RemoveAt", "M:Rhino.Geometry.Collections.BrepFaceList.SplitKinkyFaces",
        "M:Rhino.Geometry.Collections.BrepFaceList.SplitKinkyFaces(System.Double)", "M:Rhino.Geometry.Collections.BrepEdgeList.RemoveNakedMicroEdges(System.Double)",
    ];

    private static readonly ImmutableArray<string> s_optionalBrepCompactions = [
        "O:Rhino.Geometry.Brep.Join", "O:Rhino.Geometry.Brep.JoinEdges", "M:Rhino.Geometry.Collections.BrepFaceList.SplitKinkyFaces(System.Double,System.Boolean)",
        "M:Rhino.Geometry.Collections.BrepEdgeList.RemoveNakedMicroEdges(System.Double,System.Boolean)",
    ];

    private static readonly ImmutableArray<(string Index, ImmutableArray<string> Always, ImmutableArray<string> Optional)> s_renumbering = [
        ("P:Rhino.Geometry.BrepFace.FaceIndex", [.. s_brepCompactions, "O:Rhino.Geometry.Brep.CullUnusedFaces"], s_optionalBrepCompactions),
        ("P:Rhino.Geometry.BrepEdge.EdgeIndex", [.. s_brepCompactions, "O:Rhino.Geometry.Brep.CullUnusedEdges"], s_optionalBrepCompactions),
        ("P:Rhino.Geometry.BrepVertex.VertexIndex", [.. s_brepCompactions, "O:Rhino.Geometry.Brep.CullUnusedVertices"], s_optionalBrepCompactions),
        ("P:Rhino.Geometry.BrepTrim.TrimIndex", [.. s_brepCompactions, "O:Rhino.Geometry.Brep.CullUnusedTrims"], s_optionalBrepCompactions),
        ("P:Rhino.Geometry.BrepLoop.LoopIndex", [.. s_brepCompactions, "O:Rhino.Geometry.Brep.CullUnusedLoops"], s_optionalBrepCompactions),
        ("O:Rhino.Geometry.Collections.MeshVertexList.Add", [
            "O:Rhino.Geometry.Mesh.Compact", "O:Rhino.Geometry.Collections.MeshVertexList.CombineIdentical", "O:Rhino.Geometry.Collections.MeshVertexList.CullUnused",
            "O:Rhino.Geometry.Collections.MeshVertexList.Remove", "M:Rhino.Geometry.Collections.MeshFaceList.DeleteFaces(System.Collections.Generic.IEnumerable{System.Int32})",
            "M:Rhino.Geometry.Collections.MeshFaceList.RemoveAt(System.Int32)",
        ], [
            "M:Rhino.Geometry.Collections.MeshFaceList.DeleteFaces(System.Collections.Generic.IEnumerable{System.Int32},System.Boolean)",
            "M:Rhino.Geometry.Collections.MeshFaceList.RemoveAt(System.Int32,System.Boolean)",
        ]),
        ("O:Rhino.Geometry.Collections.MeshFaceList.AddFace", [
            "O:Rhino.Geometry.Collections.MeshFaceList.CullDegenerateFaces", "O:Rhino.Geometry.Collections.MeshFaceList.DeleteFaces",
            "O:Rhino.Geometry.Collections.MeshFaceList.RemoveAt", "O:Rhino.Geometry.Collections.MeshFaceList.RemoveZeroAreaFaces",
            "O:Rhino.Geometry.Collections.MeshVertexList.Remove",
        ], []),
        ("M:Rhino.DocObjects.Tables.NamedViewTable.FindByName(System.String)", ["O:Rhino.DocObjects.Tables.NamedViewTable.Delete"], []),
    ];

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) => [Camera(host), Indices(host)];

    private static AnalyzerAction.MemberReference Camera(CompilationStart host) {
        ImmutableArray<ISymbol> projections = host.Members(
            "O:Rhino.Display.RhinoViewport.ChangeToTwoPointPerspectiveProjection", "O:Rhino.DocObjects.ViewportInfo.ChangeToTwoPointPerspectiveProjection");
        ImmutableArray<ISymbol> cameraLocations = host.Members(
            "O:Rhino.Display.RhinoViewport.SetCameraLocation", "O:Rhino.Display.RhinoViewport.SetCameraLocations", "O:Rhino.DocObjects.ViewportInfo.SetCameraLocation");
        ImmutableArray<ISymbol> viewports = host.Members("P:Rhino.Display.RhinoView.MainViewport", "P:Rhino.Display.RhinoView.ActiveViewport");

        bool DiscardsLocation(IInvocationOperation projection, IOperation camera, DataFlow flow) {
            bool Affects(IOperation step, ImmutableArray<ISymbol> members)
                => step is IInvocationOperation { TargetMethod: var method, Instance: { } moved } && IsOneOf(method, members)
                && flow.SameOrigin(camera, moved, property => IsOneOf(property, viewports));

            return flow.Before(projection, step => Affects(step, cameraLocations) || Affects(step, projections)) is ( { IsEmpty: false } prior, false)
                && prior.All(step => Affects(step, cameraLocations)) && flow.Exits(projection, step => Affects(step, cameraLocations));
        }

        return new(projections, (operation, analysis)
            => operation is IInvocationOperation { Instance: { } camera } projection
                && DiscardsLocation(projection, camera, host.Flow(projection, analysis.GetControlFlowGraph(), analysis.CancellationToken))
                ? [Diagnostic.Create(Descriptors.LocationBeforeTwoPoint, projection.Syntax.GetLocation(), camera.Syntax)]
                : []);
    }

    // --- [INDICES]

    private static AnalyzerAction.MemberReference Indices(CompilationStart host) {
        ImmutableDictionary<ISymbol, (ImmutableHashSet<ISymbol> Always, ImmutableHashSet<ISymbol> Optional)> renumbering = (
            from row in s_renumbering
            let always = host.Members(row.Always).ToImmutableHashSet(DeclarationComparer.s_shared)
            let optional = host.Members(row.Optional).ToImmutableHashSet(DeclarationComparer.s_shared)
            from index in host.Members(row.Index)
            select (Index: index, Always: always, Optional: optional))
            .ToImmutableDictionary(static row => row.Index, static row => (row.Always, row.Optional), DeclarationComparer.s_shared);
        ImmutableArray<ISymbol> shapes = host.Members("T:Rhino.Geometry.Brep", "T:Rhino.Geometry.Mesh");
        ImmutableArray<ISymbol> removals = host.Members(
            "M:Rhino.DocObjects.Tables.NamedViewTable.Delete(System.Int32)", "O:Rhino.Geometry.Collections.BrepFaceList.RemoveAt",
            "O:Rhino.Geometry.Collections.MeshFaceList.RemoveAt", "M:Rhino.Geometry.Collections.MeshVertexList.Remove(System.Int32,System.Boolean)");

        IOperation? CollectionOwner(IOperation collection, DataFlow flow)
            => flow.ReachingDefinitions(collection) switch {
                [IPropertyReferenceOperation { Property.IsIndexer: false, Instance: { } shape } list] when !IsOneOf(list.Type, shapes) && IsOneOf(shape.Type, shapes) => shape,
                [var table] => table,
                _ => null,
            };

        bool RemovesHigherIndex(IInvocationOperation removal, IOperation index, IOperation collection, DataFlow flow) {
            bool IsIndex(IOperation value) => flow.ReachingDefinitions(value) is [var origin] && origin.Syntax == index.Syntax;
            bool IsRemoved(IOperation value)
                => Argument(removal, 0) is { } removed
                && ((SkipConversions(value).ConstantValue is { HasValue: true, Value: int tested }
                        && SkipConversions(removed).ConstantValue is { HasValue: true, Value: int target } && tested == target)
                    || flow.SameOrigin(value, removed, static _ => false));
            bool IsOffsetAbove(IOperation position)
                => flow.ReachingDefinitions(position) is [IBinaryOperation { OperatorMethod: null, OperatorKind: BinaryOperatorKind.Add, LeftOperand: var left, RightOperand: var right }]
                && ((right.ConstantValue is { HasValue: true, Value: int and > 0 } && IsIndex(left))
                    || (left.ConstantValue is { HasValue: true, Value: int and > 0 } && IsIndex(right)));

            return IsOneOf(removal.TargetMethod, removals) && IsSame(removal.Instance?.Type, collection.Type) && Argument(removal, 0) is { } position
                && (IsOffsetAbove(position)
                    || flow.Guarded(removal, (condition, outcome) => SkipConversions(condition) is IBinaryOperation { OperatorMethod: null, LeftOperand: var left, RightOperand: var right } test
                        && (test.OperatorKind, outcome) switch {
                            (BinaryOperatorKind.GreaterThan, true) or (BinaryOperatorKind.LessThanOrEqual, false) => IsRemoved(left) && IsIndex(right),
                            (BinaryOperatorKind.LessThan, true) or (BinaryOperatorKind.GreaterThanOrEqual, false) => IsIndex(left) && IsRemoved(right),
                            _ => false,
                        }));
        }

        IEnumerable<Diagnostic> Reuse(IOperation index, IOperation collection, ImmutableArray<object> owner, DataFlow flow,
            (ImmutableHashSet<ISymbol> Always, ImmutableHashSet<ISymbol> Optional) edits) {
            ImmutableArray<object> identity = flow.Identity(collection);
            bool Renumbers(IInvocationOperation edit, IOperation use)
                => (edits.Always.Contains(edit.TargetMethod) || (edits.Optional.Contains(edit.TargetMethod) && !SkipsCompaction(edit, flow)))
                && edit.Instance is { } receiver && CollectionOwner(receiver, flow) is { } edited && DataFlow.SameIdentity(owner, flow.Identity(edited))
                && !RemovesHigherIndex(edit, index, collection, flow)
                && flow.Reaches(index, edit, static _ => false) && flow.Reaches(edit, use, step => step.Syntax == index.Syntax)
                && !flow.Guarded(use, (condition, outcome) => DidNotChange(edit, condition, outcome, flow));

            return flow.Copies(index).Select(value =>
                ExplicitParent(value) is IArgumentOperation { Parent: IPropertyReferenceOperation { Property.IsIndexer: true, Instance: { } list } subscript }
                    && flow.ReachingDefinitions(value) is [var origin] && origin.Syntax == index.Syntax && DataFlow.SameIdentity(identity, flow.Identity(list))
                    && flow.Before(subscript, step => step is IInvocationOperation change && Renumbers(change, subscript))
                        .Nearest.OfType<IInvocationOperation>().FirstOrDefault() is { } edit
                    ? Diagnostic.Create(Descriptors.StaleComponentIndex, value.Syntax.GetLocation(), value.Syntax, DisplayName(edit.TargetMethod), (CollectionOwner(list, flow) ?? list).Syntax)
                    : null).OfType<Diagnostic>();
        }

        return new([.. renumbering.Keys], (index, analysis)
            => (index is IPropertyReferenceOperation || (index is IInvocationOperation call && !IsResultDiscarded(call)))
                && TargetSymbol(index) is { } member && renumbering.TryGetValue(member, out (ImmutableHashSet<ISymbol> Always, ImmutableHashSet<ISymbol> Optional) edits)
                && host.Flow(index, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                && IndexedCollection(index, flow) is { } collection && CollectionOwner(collection, flow) is { } owner && flow.Identity(owner) is { IsEmpty: false } identity
                ? Reuse(index, collection, identity, flow, edits)
                : []);
    }

    private static IOperation? IndexedCollection(IOperation index, DataFlow flow)
        => index switch {
            IInvocationOperation { Instance: { } table } => table,
            IPropertyReferenceOperation { Instance: { } component } => flow.ReachingDefinitions(component) switch {
                [IPropertyReferenceOperation { Property.IsIndexer: true, Instance: { } list }] => list,
                [IVariableDeclaratorOperation { Parent: IForEachLoopOperation { Collection: var list } }] => list,
                _ => null,
            },
            _ => null,
        };

    private static bool SkipsCompaction(IInvocationOperation edit, DataFlow flow)
        => Argument(edit, edit.TargetMethod.Parameters.Length - 1) is { } compact
        && (compact.ConstantValue is { HasValue: true, Value: false }
            || (flow.ReachingDefinitions(compact) is { IsEmpty: false } flags && flags.All(static flag => flag.ConstantValue is { HasValue: true, Value: false })));

    private static bool DidNotChange(IInvocationOperation edit, IOperation condition, bool outcome, DataFlow flow)
        => (DataFlow.NonzeroTest(condition, outcome) ?? (condition, outcome)) is (var result, false)
        && flow.ReachingDefinitions(result) is [var origin] && origin.Syntax == edit.Syntax;
}
