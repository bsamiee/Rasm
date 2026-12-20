using System.Collections.Immutable;
using Microsoft.CodeAnalysis;

namespace Taraz.Rhino.RhinoCommon;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Mutations(CompilationStart host) {
    private static readonly ImmutableArray<(string Owner, ImmutableArray<string> Edits)> s_geometryEdits = [
        ("GeometryBase", ["Transform", "Translate", "Scale", "Rotate", "MakeDeformable", "SetUserString", "DeleteUserString", "DeleteAllUserStrings"]),
        ("AnnotationBase", ["ClearPropertyOverrides", "RunReplace", "SetBold", "SetFacename", "SetItalic", "SetOverrideDimStyle", "SetRichText", "SetUnderline", "WrapText"]),
        ("Brep", [
            "AddEdgeCurve", "AddSurface", "AddTrimCurve", "Append", "Compact", "CullUnused2dCurves", "CullUnused3dCurves", "CullUnusedEdges", "CullUnusedFaces",
            "CullUnusedLoops", "CullUnusedSurfaces", "CullUnusedTrims", "CullUnusedVertices", "Flip", "Join", "JoinEdges", "JoinNakedEdges", "MakeValidForV2",
            "MergeCoplanarFaces", "MergeCylindricalFaces", "PrepareForBooleans", "RebuildTrimsForV2", "RemoveFins", "Repair", "SetTolerancesBoxesAndFlags", "SetTrimIsoFlags",
            "SetVertices", "Standardize", "TransformComponent",
        ]),
        ("BrepFace", ["SetMesh", "ClearMaterialChannelIndex"]),
        ("Curve", [
            "ChangeClosedCurveSeam", "ChangeDimension", "CombineShortSegments", "MakeClosed", "RemoveShortSegments", "Repair", "Reverse", "SetEndPoint", "SetStartPoint",
            "TrimInterval",
        ]),
        ("Extrusion", ["AddInnerProfile", "SetMesh", "SetOuterProfile", "SetPathAndUp"]),
        ("Hatch", ["ScalePattern", "SetGradientFill"]),
        ("Mesh", [
            "Append", "ClearSurfaceData", "ClearTextureData", "CollapseFacesByArea", "CollapseFacesByByAspectRatio", "CollapseFacesByEdgeLength", "Compact", "CopyFrom",
            "ExtractNonManifoldEdges", "FillHole", "FillHoles", "Flip", "HealNakedEdges", "MatchEdges", "MergeAllCoplanarFaces", "PatchSingleFace", "RebuildNormals", "Reduce",
            "SetSurfaceParametersFromTextureCoordinates", "SetTextureCoordinates", "Smooth", "Subdivide", "UnifyNormals", "Unweld", "UnweldEdge", "UnweldVertices", "Weld",
        ]),
        ("NurbsCurve", ["Append", "IncreaseDegree", "MakePiecewiseBezier", "MakeUniform", "Reparameterize", "SetEndCondition", "SetGrevillePoints"]),
        ("NurbsSurface", [
            "ChangeClosedSurfaceSeam", "CollapseSide", "CopyFrom", "IncreaseDegreeU", "IncreaseDegreeV", "MakeClosed", "MakeNonRational", "MakeRational", "MakeUniform",
        ]),
        ("PlaneSurface", ["SetExtents"]),
        ("PointCloud", [
            "Add", "AddRange", "AppendNew", "ClearColors", "ClearHiddenFlags", "ClearNormals", "ClearPointValues", "Insert", "InsertNew", "InsertRange", "Merge", "RemoveAt",
            "RemoveRange",
        ]),
        ("PolyCurve", ["Append", "AppendSegment", "CloseGap", "CloseGaps", "InsertSegment", "Prepend", "PrependSegment", "RemoveNesting", "RemoveSegment"]),
        ("PolylineCurve", ["SetArcLengthParameterization", "SetParameter", "SetPoint"]),
        ("SubD", [
            "ClearEdgeSharpness", "DeleteComponents", "DissolveOrDeleteComponents", "Flip", "InterpolateSurfacePoints", "MergeAllCoplanarFaces", "PackFaces", "SetEdgeSharpness",
            "SetVertexSurfacePoint", "Subdivide", "TransformComponents", "UpdateAllTagsAndSectorCoefficients",
        ]),
        ("Surface", ["SetDomain"]),
        ("TextEntity", ["Transform"]),
    ];

    private static readonly ImmutableArray<(string Owner, ImmutableArray<string> Edits)> s_componentEdits = [
        ("BrepCurveList", ["Add"]),
        ("BrepEdgeList", ["Add", "MergeAllEdges", "MergeEdge", "RemoveNakedMicroEdges", "SplitEdgeAtParameters", "SplitKinkyEdge"]),
        ("BrepFaceList", [
            "Add", "AddConeFace", "AddRuledFace", "ClearPerFaceColors", "ExtractFace", "Flip", "RemoveAt", "RemoveSlits", "ShrinkFaces", "SplitBipolarFaces", "SplitClosedFaces",
            "SplitFaceAtTangents", "SplitFacesAtTangents", "SplitKinkyFace", "SplitKinkyFaces", "StandardizeFaceSurface", "StandardizeFaceSurfaces",
        ]),
        ("BrepLoopList", ["Add", "AddOuterLoop", "AddPlanarFaceLoop"]),
        ("BrepTrimList", ["Add", "AddCurveOnFace", "AddSingularTrim", "MatchEnds"]),
        ("BrepVertexList", ["Add", "AddPointOnFace"]),
        ("MeshFaceList", [
            "AddFace", "AddFaces", "Clear", "ConvertNonPlanarQuadsToTriangles", "ConvertQuadsToTriangles", "ConvertTrianglesToQuads", "CullDegenerateFaces", "DeleteFaces",
            "Destroy", "ExtractDuplicateFaces", "ExtractFaces", "Insert", "MergeAdjacentFaces", "RemoveAt", "RemoveZeroAreaFaces", "SetFace",
        ]),
        ("MeshFaceNormalList", ["AddFaceNormal", "Clear", "ComputeFaceNormals", "Destroy", "SetFaceNormal", "UnitizeFaceNormals"]),
        ("MeshNgonList", [
            "AddNgon", "AddNgons", "AddPlanarNgons", "Clear", "Insert", "RemoveAllNgons", "RemoveAt", "RemoveNgons", "ReverseOuterBoundary", "SetNgon",
        ]),
        ("MeshPrincipalCurvatureList", ["Add", "Clear", "Destroy", "SetSurfaceCurvature"]),
        ("MeshTextureCoordinateList", [
            "Add", "AddRange", "Clear", "Destroy", "NormalizeTextureCoordinates", "ReverseTextureCoordinates", "SetTextureCoordinate", "SetTextureCoordinates",
            "TransposeTextureCoordinates",
        ]),
        ("MeshTopologyEdgeList", ["CollapseEdge", "SplitEdge", "SwapEdge"]),
        ("MeshTopologyVertexList", []),
        ("MeshVertexColorList", ["Add", "AddRange", "AppendColors", "Clear", "CreateMonotoneMesh", "Destroy", "SetColor", "SetColors"]),
        ("MeshVertexList", [
            "Add", "AddVertices", "Align", "Clear", "CombineIdentical", "CullUnused", "Destroy", "Hide", "HideAll", "Remove", "SetVertex", "Show", "ShowAll",
        ]),
        ("MeshVertexNormalList", ["Add", "AddRange", "Clear", "ComputeNormals", "Destroy", "Flip", "SetNormal", "SetNormals", "UnitizeNormals"]),
        ("MeshVertexStatusList", ["Add", "AddRange", "Clear", "Destroy"]),
        ("NurbsCurveKnotList", ["ClampEnd", "CreatePeriodicKnots", "CreateUniformKnots", "InsertKnot", "RemoveKnotAt", "RemoveKnots", "RemoveMultipleKnots"]),
        ("NurbsCurvePointList", ["ChangeEndWeights", "MakeNonRational", "MakeRational", "SetPoint", "SetWeight"]),
        ("NurbsSurfaceKnotList", ["ClampEnd", "CreatePeriodicKnots", "CreateUniformKnots", "InsertKnot", "RemoveKnots", "RemoveKnotsAt", "RemoveMultipleKnots"]),
        ("NurbsSurfacePointList", ["SetControlPoint", "SetPoint", "SetWeight"]),
        ("SubDEdgeList", ["Add", "FindOrAdd", "SetEdgeTags"]),
        ("SubDFaceList", ["Add", "ClearPerFaceColors"]),
        ("SubDVertexList", ["Add", "SetVertexTags"]),
    ];

    private static readonly ImmutableArray<string> s_objectEdits = [
        "AddRhinoObject", "Add", "AddPoint", "AddPoints", "AddPointCloud", "AddOrderedPointCloud", "AddClippingPlane", "AddRadialDimension", "AddRectangle",
        "AddBox", "AddLine", "AddPolyline", "AddArc", "AddCircle", "AddEllipse", "AddSphere", "AddCurve", "AddTextDot", "AddText", "AddLeader",
        "AddLinearDimension", "AddAngularDimension", "AddOrdinateDimension", "AddCentermark", "AddSubD", "AddSurface", "AddExtrusion", "AddClippingPlaneSurface",
        "AddMesh", "AddBrep", "AddExplodedInstancePieces", "AddInstanceObject", "AddHatch", "AddMorphControl", "AddPictureFrame", "Delete", "DeleteGrip",
        "DeleteGrips", "Duplicate", "GripUpdate", "ModifyAttributes", "ModifyRenderMaterial", "ModifyTextureMapping", "Replace", "ReplaceInstanceObject",
        "Transform", "TransformWithHistory", "Undelete", "Purge", "Hide", "Show", "Lock", "Unlock",
    ];

    private static readonly ImmutableArray<(string Table, ImmutableArray<string> Edits)> s_tableEdits = [
        ("BitmapTable", ["AddBitmap", "Delete", "DeleteBitmap"]),
        ("DimStyleTable", ["Add", "Delete", "Modify", "PurgeUnused", "SetCurrent", "SetCurrentDimensionStyleIndex"]),
        ("GroupTable", ["Add", "AddToGroup", "ChangeGroupName", "Delete", "Hide", "Lock", "PurgeUnused", "Show", "Undelete", "Unlock"]),
        ("HatchPatternTable", ["Add", "Delete", "Modify", "PurgeUnused", "Rename"]),
        ("InstanceDefinitionTable", [
            "Add", "Compact", "CreateFromFile", "Delete", "DestroySourceArchive", "MakeSourcePathRelative", "Modify", "ModifyGeometry", "ModifyInsertionPlane",
            "ModifyInsertionPoint", "ModifySourceArchive", "Purge", "PurgeUnused", "RefreshLinkedBlock", "Undelete", "UndoModify", "UpdateLinkedInstanceDefinition",
        ]),
        ("LayerTable", [
            "Add", "AddPath", "AddReferenceLayer", "CreateLayer", "Delete", "Duplicate", "ForceLayerVisible", "Modify", "Purge", "PurgeUnused", "SetCurrentLayerIndex",
            "SortByLayerName", "Undelete", "UndoModify",
        ]),
        ("LightTable", ["Add", "Delete", "Modify", "Undelete"]),
        ("LinetypeTable", [
            "Add", "AddReferenceLinetype", "Delete", "LoadDefaultLinetypes", "Modify", "PurgeUnused", "SetCurrentLinetypeIndex", "Undelete", "UndoModify",
        ]),
        ("MarkupTable", ["Add", "AddReferenceMarkup", "Create", "Delete", "Duplicate", "Modify"]),
        ("MaterialTable", ["Add", "Delete", "DeleteAt", "Modify", "ResetMaterial"]),
        ("NamedConstructionPlaneTable", ["Add", "Delete"]),
        ("NamedLayerStateTable", ["Delete", "Import", "Rename", "Restore", "Save"]),
        ("NamedPositionTable", ["Append", "Delete", "Rename", "Restore", "Save", "Update"]),
        ("NamedSelectionTable", ["Append", "Delete", "Rename", "Save"]),
        ("NamedViewTable", ["Add", "Delete", "Rename"]),
        ("PageViewGroupTable", ["Add", "Delete", "Modify", "Undelete", "UndoModify"]),
        ("SectionStyleTable", ["Add", "AddReferenceSectionStyle", "Delete", "Modify"]),
        ("StringTable", ["Delete", "SetString"]),
    ];

    // --- [GEOMETRY]

    internal ImmutableHashSet<ISymbol> Components { get; } = [
        with(DeclarationComparer.s_shared), .. s_componentEdits.Select(row => host.Type($"T:Rhino.Geometry.Collections.{row.Owner}")).OfType<INamedTypeSymbol>(),
    ];

    internal ImmutableHashSet<ISymbol> Geometry { get; } = [
        with(DeclarationComparer.s_shared),
        .. Methods(host, "Rhino.Geometry", s_geometryEdits),
        .. Methods(host, "Rhino.Geometry.Collections", s_componentEdits),
        .. host.Members("M:Rhino.Geometry.Surface.Extend(System.Int32,Rhino.Geometry.Interval)"),
    ];

    // --- [DOCUMENTS]

    internal ImmutableArray<ISymbol> Scripts { get; } = host.Members("O:Rhino.RhinoApp.RunScript");

    private ImmutableArray<ISymbol> MenuScripts { get; } = host.Members("O:Rhino.RhinoApp.RunMenuScript");

    internal bool IsScript(ISymbol member) => IsOneOf(member, Scripts) || IsOneOf(member, MenuScripts);

    internal ImmutableArray<ISymbol> Commits { get; } = host.Members(
        "O:Rhino.DocObjects.RhinoObject.CommitChanges", "O:Rhino.DocObjects.Tables.ObjectTable.ModifyAttributes", "O:Rhino.DocObjects.Tables.ObjectTable.Replace");

    internal ImmutableHashSet<ISymbol> Objects
        => field ??= [with(DeclarationComparer.s_shared), .. GetMethods(host.Type("T:Rhino.DocObjects.Tables.ObjectTable"), s_objectEdits), .. Commits];

    internal ImmutableHashSet<ISymbol> Document
        => field ??= [with(DeclarationComparer.s_shared), .. Objects, .. Methods(host, "Rhino.DocObjects.Tables", s_tableEdits), .. Scripts, .. MenuScripts];

    private static IEnumerable<IMethodSymbol> Methods(CompilationStart host, string space, ImmutableArray<(string Owner, ImmutableArray<string> Edits)> groups)
        => groups.SelectMany(row => GetMethods(host.Type($"T:{space}.{row.Owner}"), row.Edits));
}
