using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.RhinoCommon;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class LocationBeforeTwoPointRule() : CompilationStartAnalyzer(Descriptors.LocationBeforeTwoPoint) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Members("O:Rhino.Display.RhinoViewport.ChangeToTwoPointPerspectiveProjection", "O:Rhino.DocObjects.ViewportInfo.ChangeToTwoPointPerspectiveProjection")
            is { IsEmpty: false } projections
            ? BuildActions(host, projections)
            : [];

    private static IEnumerable<AnalyzerAction> BuildActions(CompilationStart host, ImmutableArray<ISymbol> projections) {
        ImmutableArray<ISymbol> cameraLocations = host.Members(
            "O:Rhino.Display.RhinoViewport.SetCameraLocation", "O:Rhino.Display.RhinoViewport.SetCameraLocations", "O:Rhino.DocObjects.ViewportInfo.SetCameraLocation");
        ImmutableArray<ISymbol> viewports = host.Members("P:Rhino.Display.RhinoView.MainViewport", "P:Rhino.Display.RhinoView.ActiveViewport");

        bool DiscardsLocation(IInvocationOperation projection, IOperation camera, DataFlow flow) {
            bool MovesCamera(IOperation step)
                => step is IInvocationOperation { TargetMethod: var method, Instance: { } moved } && IsOneOf(method, cameraLocations)
                && flow.SameOrigin(camera, moved, property => IsOneOf(property, viewports));

            return flow.Before(projection, MovesCamera) is ( { IsEmpty: false }, false) && flow.Exits(projection, MovesCamera);
        }

        return [
            new AnalyzerAction.MemberReference(projections, (operation, analysis)
                => operation is IInvocationOperation { Instance: { } camera } projection
                    && DiscardsLocation(projection, camera, host.Flow(projection, analysis.GetControlFlowGraph(), analysis.CancellationToken))
                    ? [Diagnostic.Create(Descriptors.LocationBeforeTwoPoint, projection.Syntax.GetLocation(), camera.Syntax)]
                    : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class StaleComponentIndexRule() : CompilationStartAnalyzer(Descriptors.StaleComponentIndex) {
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

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => (from row in s_renumbering
            from index in host.Members(row.Index)
            select (Index: index, Always: host.Members(row.Always), Optional: host.Members(row.Optional)))
            .ToImmutableDictionary(static row => row.Index, static row => (row.Always, row.Optional), SymbolEqualityComparer.Default)
            is { IsEmpty: false } renumbering
            ? BuildActions(host, renumbering)
            : [];

    private static IEnumerable<AnalyzerAction> BuildActions(
        CompilationStart host, ImmutableDictionary<ISymbol, (ImmutableArray<ISymbol> Always, ImmutableArray<ISymbol> Optional)> renumbering) {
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
                    || (IsSameValue(SkipConversions(value), SkipConversions(removed)) && flow.Definitions(SkipConversions(value)).SequenceEqual(flow.Definitions(SkipConversions(removed)))));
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

        bool Renumbers(IInvocationOperation edit, IOperation index, IOperation collection, ImmutableArray<object> owner, IOperation use, DataFlow flow)
            => TargetSymbol(index) is { } member && renumbering.TryGetValue(OriginalDeclaration(member), out (ImmutableArray<ISymbol> Always, ImmutableArray<ISymbol> Optional) edits)
            && (IsOneOf(edit.TargetMethod, edits.Always) || (IsOneOf(edit.TargetMethod, edits.Optional) && !SkipsCompaction(edit, flow)))
            && edit.Instance is { } receiver && CollectionOwner(receiver, flow) is { } edited && DataFlow.SameIdentity(owner, flow.Identity(edited))
            && !RemovesHigherIndex(edit, index, collection, flow)
            && flow.Reaches(index, edit, static _ => false) && flow.Reaches(edit, use, step => step.Syntax == index.Syntax)
            && !flow.Guarded(use, (condition, outcome) => DidNotChange(edit, condition, outcome, flow));

        Diagnostic? StaleUse(IOperation index, IOperation collection, ImmutableArray<object> owner, DataFlow flow, IOperation value)
            => flow.ReachingDefinitions(value) is [var origin] && origin.Syntax == index.Syntax
                && ExplicitParent(value) is IArgumentOperation { Parent: IPropertyReferenceOperation { Property.IsIndexer: true, Instance: { } list } subscript }
                && DataFlow.SameIdentity(flow.Identity(collection), flow.Identity(list))
                && flow.Before(subscript, step => step is IInvocationOperation change && Renumbers(change, index, collection, owner, subscript, flow))
                    .Nearest.OfType<IInvocationOperation>().FirstOrDefault() is { } edit
                ? Diagnostic.Create(Descriptors.StaleComponentIndex, value.Syntax.GetLocation(), value.Syntax, DisplayName(edit.TargetMethod), (CollectionOwner(list, flow) ?? list).Syntax)
                : null;

        return [
            new AnalyzerAction.MemberReference([.. renumbering.Keys], (index, analysis)
                => (index is IPropertyReferenceOperation || (index is IInvocationOperation call && !IsResultDiscarded(call)))
                    && host.Flow(index, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && IndexedCollection(index, flow) is { } collection && CollectionOwner(collection, flow) is { } owner && flow.Identity(owner) is { IsEmpty: false } identity
                    ? flow.Copies(index).Select(value => StaleUse(index, collection, identity, flow, value)).OfType<Diagnostic>()
                    : []),
        ];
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
        => (!outcome && flow.ReachingDefinitions(condition).Any(origin => origin.Syntax == edit.Syntax))
        || (DataFlow.NonzeroTest(condition, outcome) is (var count, false) && flow.ReachingDefinitions(count).Any(origin => origin.Syntax == edit.Syntax));
}
