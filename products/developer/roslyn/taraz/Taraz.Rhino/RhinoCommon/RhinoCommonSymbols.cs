using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.RhinoCommon;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class RhinoCommonSymbols(CompilationStart host) {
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

    private static readonly ImmutableArray<string> s_compactions = [
        "O:Rhino.Geometry.Brep.Compact", "O:Rhino.Geometry.Brep.Join", "O:Rhino.Geometry.Brep.JoinEdges", "O:Rhino.Geometry.Brep.MergeCoplanarFaces",
        "O:Rhino.Geometry.Brep.MergeCylindricalFaces", "O:Rhino.Geometry.Brep.PrepareForBooleans", "O:Rhino.Geometry.Collections.BrepFaceList.RemoveAt",
        "M:Rhino.Geometry.Collections.BrepFaceList.SplitKinkyFaces(System.Double,System.Boolean)", "O:Rhino.Geometry.Collections.BrepEdgeList.RemoveNakedMicroEdges",
    ];

    private static readonly ImmutableArray<(string Index, ImmutableArray<string> Edits)> s_renumberingEdits = [
        ("P:Rhino.Geometry.BrepFace.FaceIndex", [.. s_compactions, "O:Rhino.Geometry.Brep.CullUnusedFaces"]),
        ("P:Rhino.Geometry.BrepEdge.EdgeIndex", [.. s_compactions, "O:Rhino.Geometry.Brep.CullUnusedEdges"]),
        ("P:Rhino.Geometry.BrepVertex.VertexIndex", [.. s_compactions, "O:Rhino.Geometry.Brep.CullUnusedVertices"]),
        ("P:Rhino.Geometry.BrepTrim.TrimIndex", [.. s_compactions, "O:Rhino.Geometry.Brep.CullUnusedTrims"]),
        ("P:Rhino.Geometry.BrepLoop.LoopIndex", [.. s_compactions, "O:Rhino.Geometry.Brep.CullUnusedLoops"]),
        ("O:Rhino.Geometry.Collections.MeshVertexList.Add", [
            "O:Rhino.Geometry.Mesh.Compact", "O:Rhino.Geometry.Collections.MeshVertexList.CombineIdentical", "O:Rhino.Geometry.Collections.MeshVertexList.CullUnused",
            "O:Rhino.Geometry.Collections.MeshVertexList.Remove",
        ]),
        ("O:Rhino.Geometry.Collections.MeshFaceList.AddFace", [
            "O:Rhino.Geometry.Collections.MeshFaceList.CullDegenerateFaces", "O:Rhino.Geometry.Collections.MeshFaceList.DeleteFaces",
            "O:Rhino.Geometry.Collections.MeshFaceList.RemoveAt",
        ]),
        ("M:Rhino.DocObjects.Tables.NamedViewTable.FindByName(System.String)", ["O:Rhino.DocObjects.Tables.NamedViewTable.Delete"]),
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
    private readonly INamespaceSymbol? _interface = host.Type("T:Rhino.UI.Dialogs") is { ContainingNamespace: var container } ? host.Compilation.GetCompilationNamespace(container) : null;

    // --- [TYPES]

    internal INamedTypeSymbol? Document { get; } = host.Type("T:Rhino.RhinoDoc");

    internal INamedTypeSymbol? App { get; } = host.Type("T:Rhino.RhinoApp");

    internal INamedTypeSymbol? PlugIn { get; } = host.Type("T:Rhino.PlugIns.PlugIn");

    internal INamedTypeSymbol? Command { get; } = host.Type("T:Rhino.Commands.Command");

    internal INamedTypeSymbol? CommandStyle { get; } = host.Type("T:Rhino.Commands.CommandStyleAttribute");

    internal INamedTypeSymbol? RhinoObject { get; } = host.Type("T:Rhino.DocObjects.RhinoObject");

    internal INamedTypeSymbol? Geometry { get; } = host.Type("T:Rhino.Geometry.GeometryBase");

    internal INamedTypeSymbol? Conduit { get; } = host.Type("T:Rhino.Display.DisplayConduit");

    internal INamedTypeSymbol? Control { get; } = host.Type("T:Eto.Forms.Control");

    // --- [DOCUMENTS]

    internal ImmutableArray<ISymbol> ActiveDocument { get; } = host.Members("P:Rhino.RhinoDoc.ActiveDoc");

    internal ImmutableArray<ISymbol> Equalities { get; } = host.Members(
        "M:System.Object.ReferenceEquals(System.Object,System.Object)", "M:System.Object.Equals(System.Object,System.Object)",
        "M:System.Object.Equals(System.Object)", "M:System.IEquatable`1.Equals(`0)");

    internal ImmutableArray<ISymbol> MainWindow { get; } = host.Members("P:Rhino.UI.RhinoEtoApp.MainWindow");

    internal ImmutableArray<ISymbol> DocumentWindow { get; } = host.Members("O:Rhino.UI.RhinoEtoApp.MainWindowForDocument");

    internal ImmutableArray<ISymbol> Serials { get; } = host.Members("P:Rhino.RhinoDoc.RuntimeSerialNumber");

    internal ImmutableArray<ISymbol> DocumentlessOverloads
        => field.IsDefault
            ? field = [
                .. from active in host.Members(
                       "O:Rhino.RhinoApp.RunScript", "O:Rhino.RhinoApp.SetFocusToMainWindow",
                       "O:Rhino.UI.StatusBar.ShowProgressMeter", "O:Rhino.UI.StatusBar.UpdateProgressMeter", "O:Rhino.UI.StatusBar.HideProgressMeter",
                       "O:Rhino.UI.Panels.ClosePanel", "O:Rhino.UI.DrawingUtilities.CreateMeshPreviewImage",
                       "O:Rhino.Input.RhinoGet.GetPointOnMesh", "O:Rhino.Render.RenderContentType.NewContentFromTypeId").OfType<IMethodSymbol>()
                   where active.ContainingType.GetMembers(active.Name).OfType<IMethodSymbol>().Any(overload
                       => overload.Parameters.Length == active.Parameters.Length + 1 && overload.Arity == active.Arity && overload.IsStatic == active.IsStatic
                       && SymbolEqualityComparer.Default.Equals(overload.ReturnType, active.ReturnType)
                       && overload.Parameters.Any(document => (document.Type.SpecialType is SpecialType.System_UInt32 || IsSame(document.Type, Document))
                           && overload.Parameters.Remove(document).Zip(active.Parameters, static (parameter, counterpart)
                               => parameter.RefKind == counterpart.RefKind && SymbolEqualityComparer.Default.Equals(parameter.Type, counterpart.Type)).All(static isSame => isSame)))
                   select active,
            ]
            : field;

    internal ImmutableArray<ISymbol> Headless { get; } = host.Members("O:Rhino.RhinoDoc.CreateHeadless", "O:Rhino.RhinoDoc.OpenHeadless");

    internal ImmutableArray<ISymbol> Objects { get; } = host.Members("P:Rhino.RhinoDoc.Objects");

    internal ImmutableArray<ISymbol> RuntimeData { get; } = host.Members("P:Rhino.RhinoDoc.RuntimeData");

    internal ImmutableArray<ISymbol> ObjectStates { get; } = host.Members("P:Rhino.DocObjects.RhinoObject.Attributes", "P:Rhino.DocObjects.RhinoObject.Geometry");

    internal ImmutableArray<ISymbol> ObjectLookups { get; } = host.Members(
        "M:Rhino.DocObjects.ObjRef.Object", "M:Rhino.DocObjects.RhinoObject.FromRuntimeSerialNumber(System.UInt32)");

    internal ImmutableArray<ISymbol> ObjectIds { get; } = host.Members("P:Rhino.DocObjects.RhinoObject.Id");

    internal ImmutableArray<ISymbol> AttributeEdits { get; } = host.Members([
        .. from edit in new[] {
               "Transform", "SetCustomSectionStyle", "RemoveCustomSectionStyle", "SetCustomLinetype", "RemoveCustomLinetype", "SetDisplayModeOverride",
               "RemoveDisplayModeOverride", "AddHideInDetailOverride", "RemoveHideInDetailOverride", "SetActiveInViewportOverrides", "AddActiveInViewportOverride",
               "RemoveActiveInViewportOverride", "SetObjectFrame", "ClearRenderingAttributes", "AddToGroup", "RemoveFromGroup", "RemoveFromAllGroups", "SetUserString",
               "DeleteUserString", "DeleteAllUserStrings",
           }
           select $"O:Rhino.DocObjects.ObjectAttributes.{edit}",
    ]);

    internal ImmutableArray<ISymbol> Commits { get; } = host.Members(
        "O:Rhino.DocObjects.RhinoObject.CommitChanges", "O:Rhino.DocObjects.Tables.ObjectTable.ModifyAttributes", "O:Rhino.DocObjects.Tables.ObjectTable.Replace");

    internal ImmutableArray<ISymbol> ObjectFinds { get; } = host.Members(
        "M:Rhino.DocObjects.Tables.ObjectTable.FindId(System.Guid)", "M:Rhino.DocObjects.Tables.ObjectTable.Find(System.Guid)");

    internal ILookup<ISymbol, ISymbol> TextureStores { get; } = (
        from texture in host.Members("T:Rhino.DocObjects.Texture")
        from owner in host.Members(
            "T:Rhino.DocObjects.Material", "T:Rhino.DocObjects.PhysicallyBasedMaterial", "T:Rhino.Display.DisplayMaterial", "T:Rhino.Display.DisplayAttributeMaterial")
            .OfType<INamedTypeSymbol>()
        from read in owner.GetMembers().OfType<IMethodSymbol>()
        where read.Name.StartsWith("Get", StringComparison.Ordinal) && IsSame(read.ReturnType is IArrayTypeSymbol { ElementType: var element } ? element : read.ReturnType, texture)
        from write in owner.GetMembers($"Set{read.Name[3..].TrimEnd('s')}").OfType<IMethodSymbol>()
        where write.Parameters is [{ Type: var stored }, ..] && IsSame(stored, texture)
        select (Read: (ISymbol)read, Write: write)).ToLookup(static pair => pair.Read, static ISymbol (pair) => pair.Write, SymbolEqualityComparer.Default);

    // --- [COMMANDS]

    internal ImmutableArray<ISymbol> RunCommand { get; } = host.Members("M:Rhino.Commands.Command.RunCommand(Rhino.RhinoDoc,Rhino.Commands.RunMode)");

    internal IFieldSymbol? ScriptRunner { get; } = host.Members("F:Rhino.Commands.Style.ScriptRunner").OfType<IFieldSymbol>().FirstOrDefault();

    internal ImmutableArray<ISymbol> Scripts { get; } = host.Members("O:Rhino.RhinoApp.RunScript");

    internal ImmutableArray<ISymbol> MenuScripts { get; } = host.Members("O:Rhino.RhinoApp.RunMenuScript");

    internal ImmutableDictionary<string, ImmutableArray<ISymbol>> ScriptedCommands { get; } = new[] {
        (Command: "Export", Members: host.Members("O:Rhino.RhinoDoc.ExportSelected", "O:Rhino.RhinoDoc.Export")),
        (Command: "Import", Members: host.Members("O:Rhino.RhinoDoc.Import")),
        (Command: "Save", Members: host.Members("O:Rhino.RhinoDoc.Save")),
        (Command: "SaveAs", Members: host.Members("O:Rhino.RhinoDoc.SaveAs")),
        (Command: "Purge", Members: host.Members("O:Rhino.RhinoDoc.Purge")),
        (Command: "Undo", Members: host.Members("O:Rhino.RhinoDoc.Undo")),
        (Command: "Redo", Members: host.Members("O:Rhino.RhinoDoc.Redo")),
        (Command: "SelNone", Members: host.Members("O:Rhino.DocObjects.Tables.ObjectTable.UnselectAll")),
        (Command: "Zoom Extents", Members: host.Members("O:Rhino.Display.RhinoViewport.ZoomExtents")),
        (Command: "Zoom Selected", Members: host.Members("O:Rhino.Display.RhinoViewport.ZoomExtentsSelected")),
    }.ToImmutableDictionary(static row => row.Command, static row => row.Members, StringComparer.OrdinalIgnoreCase);

    internal ImmutableArray<ISymbol> Deletions { get; } = host.Members("E:Rhino.RhinoDoc.DeleteRhinoObject");

    internal ImmutableArray<ISymbol> Inputs { get; } = host.Members(
        "O:Rhino.UI.UserInterfaceObjectBase.OnMouseDown", "O:Rhino.UI.UserInterfaceObjectBase.OnMouseUp", "O:Rhino.UI.UserInterfaceObjectBase.OnMouseMove",
        "O:Rhino.UI.UserInterfaceObjectBase.OnMouseClick", "O:Rhino.UI.UserInterfaceObjectBase.OnMouseDoubleClick", "O:Rhino.UI.RotationGripUserInterfaceObject.OnRotationDrag",
        "O:Rhino.UI.GripUserInterfaceObject.OnDrag", "O:Rhino.UI.UserInterfaceSlider.OnValueChanged", "O:Rhino.UI.UserInterfaceCheckBox.OnCheckedChanged",
        "O:Rhino.UI.UserInterfaceRadioButton.OnCheckedChanged", "O:Rhino.UI.UserInterfaceDropDown.OnSelectedIndexChanged", "O:Rhino.UI.UserInterfaceTextBox.OnTextChanged",
        "O:Rhino.UI.UserInterfaceTextBox.OnTextCommitted");

    internal ImmutableArray<ISymbol> InputEvents { get; } = host.Members(
        "E:Rhino.UI.UserInterfaceButton.Click", "E:Rhino.UI.UserInterfaceSlider.ValueChanged", "E:Rhino.UI.UserInterfaceCheckBox.CheckedChanged",
        "E:Rhino.UI.UserInterfaceRadioButton.CheckedChanged", "E:Rhino.UI.UserInterfaceDropDown.SelectedIndexChanged", "E:Rhino.UI.UserInterfaceTextBox.TextChanged",
        "E:Rhino.UI.UserInterfaceTextBox.TextCommitted");

    internal ImmutableArray<ISymbol> RecordedInputs { get; } = host.Members("O:Rhino.UI.UserInterfaceObjectBase.OnRunCommand");

    internal ImmutableArray<ISymbol> UndoRecords { get; } = host.Members("O:Rhino.RhinoDoc.BeginUndoRecord");

    internal ImmutableArray<ISymbol> ObjectEdits { get; } = host.Members([
        .. from edit in new[] {
               "AddRhinoObject", "Add", "AddPoint", "AddPoints", "AddPointCloud", "AddOrderedPointCloud", "AddClippingPlane", "AddRadialDimension", "AddRectangle",
               "AddBox", "AddLine", "AddPolyline", "AddArc", "AddCircle", "AddEllipse", "AddSphere", "AddCurve", "AddTextDot", "AddText", "AddLeader",
               "AddLinearDimension", "AddAngularDimension", "AddOrdinateDimension", "AddCentermark", "AddSubD", "AddSurface", "AddExtrusion", "AddClippingPlaneSurface",
               "AddMesh", "AddBrep", "AddExplodedInstancePieces", "AddInstanceObject", "AddHatch", "AddMorphControl", "AddPictureFrame", "Delete", "DeleteGrip",
               "DeleteGrips", "Duplicate", "GripUpdate", "ModifyAttributes", "ModifyRenderMaterial", "ModifyTextureMapping", "Replace", "ReplaceInstanceObject",
               "Transform", "TransformWithHistory", "Undelete", "Purge", "Hide", "Show", "Lock", "Unlock",
           }
           select $"O:Rhino.DocObjects.Tables.ObjectTable.{edit}",
    ]);

    internal ImmutableArray<ISymbol> TableEdits { get; } = [
        .. from row in s_tableEdits
           from name in row.Edits
           from edit in host.Members($"O:Rhino.DocObjects.Tables.{row.Table}.{name}")
           select edit,
    ];

    // --- [THREADS]

    internal ImmutableArray<ISymbol> BlockingDispatchers { get; } = host.Members("O:Rhino.RhinoApp.InvokeAndWait", "O:Eto.Forms.Application.Invoke");

    internal ImmutableArray<ISymbol> AwaitableDispatchers { get; } = host.Members("O:Eto.Forms.Application.InvokeAsync");

    internal ImmutableArray<ISymbol> AsynchronousDispatchers => field.IsDefault ? field = [.. AwaitableDispatchers, .. host.Members("O:Eto.Forms.Application.AsyncInvoke")] : field;

    internal ImmutableArray<ISymbol> Dispatchers => field.IsDefault ? field = [.. BlockingDispatchers, .. AsynchronousDispatchers, .. host.Members("O:Rhino.RhinoApp.InvokeOnUiThread")] : field;

    internal ImmutableArray<ISymbol> Waits { get; } = host.Members(
        "O:System.Threading.Tasks.Task.Wait", "P:System.Threading.Tasks.Task`1.Result", "O:System.Runtime.CompilerServices.TaskAwaiter.GetResult",
        "O:System.Runtime.CompilerServices.TaskAwaiter`1.GetResult", "O:System.Runtime.CompilerServices.ConfiguredTaskAwaitable.ConfiguredTaskAwaiter.GetResult",
        "O:System.Runtime.CompilerServices.ConfiguredTaskAwaitable`1.ConfiguredTaskAwaiter.GetResult");

    internal ImmutableArray<ISymbol> Awaiters { get; } = host.Members(
        "O:System.Threading.Tasks.Task.GetAwaiter", "O:System.Threading.Tasks.Task`1.GetAwaiter",
        "O:System.Threading.Tasks.Task.ConfigureAwait", "O:System.Threading.Tasks.Task`1.ConfigureAwait",
        "O:System.Runtime.CompilerServices.ConfiguredTaskAwaitable.GetAwaiter", "O:System.Runtime.CompilerServices.ConfiguredTaskAwaitable`1.GetAwaiter");

    internal ImmutableArray<ISymbol> Disposals { get; } = host.Members("M:System.IDisposable.Dispose", "M:System.IAsyncDisposable.DisposeAsync");

    internal ImmutableArray<ISymbol> Backgrounds { get; } = [
        .. host.Members(
            $"O:{typeof(Task).FullName}.{nameof(Task.Run)}",
            $"O:{typeof(TaskFactory).FullName}.{nameof(TaskFactory.StartNew)}",
            $"O:{typeof(TaskFactory<>).FullName}.{nameof(TaskFactory<>.StartNew)}",
            $"O:{typeof(ThreadPool).FullName}.{nameof(ThreadPool.QueueUserWorkItem)}",
            $"O:{typeof(ThreadPool).FullName}.{nameof(ThreadPool.UnsafeQueueUserWorkItem)}",
            $"O:{typeof(ThreadPool).FullName}.{nameof(ThreadPool.RegisterWaitForSingleObject)}",
            $"O:{typeof(ThreadPool).FullName}.{nameof(ThreadPool.UnsafeRegisterWaitForSingleObject)}"),
        .. host.Type(typeof(Thread))?.InstanceConstructors ?? [],
    ];

    internal ImmutableArray<ISymbol> Concurrency { get; } = host.Members(
        $"O:{typeof(Parallel).FullName}.{nameof(Parallel.For)}", $"O:{typeof(Parallel).FullName}.{nameof(Parallel.ForEach)}",
        $"O:{typeof(Parallel).FullName}.{nameof(Parallel.Invoke)}", "O:System.Threading.Tasks.Parallel.ForAsync", "O:System.Threading.Tasks.Parallel.ForEachAsync",
        $"O:{typeof(Timer).FullName}.#ctor", "O:System.TimeProvider.CreateTimer");

    internal ImmutableArray<ISymbol> ThreadBound { get; } = host.Members(
        "M:Rhino.Runtime.InProcess.RhinoCore.Run", "M:Rhino.Runtime.InProcess.RhinoCore.RaiseIdle", "M:Rhino.Runtime.InProcess.RhinoCore.DoIdle",
        "M:Rhino.Runtime.InProcess.RhinoCore.DoEvents", "O:Rhino.Runtime.InProcess.RhinoCore.InvokeInHostContext", "M:Rhino.Runtime.Skin.OpenNewDocument(System.String)",
        "M:Eto.Forms.Application.RunIteration",
        "O:Rhino.Display.ViewRecorder.Start", "O:Rhino.Display.ViewRecorder.StartScreenRegion", "O:Rhino.Runtime.Notifications.Notification.ExecuteAssemblyProtectedCode",
        "O:Rhino.Runtime.Notifications.Notification.ShowModal",
        "O:Rhino.Runtime.Notifications.Notification.HideModal", "O:Rhino.Runtime.Notifications.Notification.RemoveMetadata",
        "O:Rhino.Geometry.ClippingDrawingInputs.AddFromDocument", "O:Grasshopper2.Doc.FileUtility.PickNewSaveBackupFolder",
        "P:Grasshopper2.Components.Standard.ConstraintEquations.Network", "P:Grasshopper2.Components.Standard.ConstraintGeometry.Sketch");

    internal ImmutableArray<ISymbol> Watchers { get; } = [.. host.Type("T:Rhino.EventWatcher")?.GetMembers().OfType<IEventSymbol>() ?? []];

    internal ImmutableArray<ISymbol> RunningInRhino { get; } = host.Members("P:Rhino.Runtime.HostUtils.RunningInRhino");

    internal ImmutableArray<ISymbol> NativeStates { get; } = host.Members([
        .. from state in new[] {
               "SdkVersion", "SdkServiceRelease", "ExeVersion", "ExeServiceRelease", "BuildDate", "VersionControlRevision", "SerialNumber", "LicenseUserName",
               "LicenseUserOrganization", "InstallationTypeString", "Name", "NodeType", "InstallationType", "SchemeName", "CheckNewObject", "Rhino2Id", "Rhino3Id",
               "Rhino4Id", "Rhino5Id", "Rhino6Id", "Rhino7Id", "CurrentRhinoId", "IsParentDesktop", "IsRunningAutomated", "IsRunningHeadless", "IsRunningBatchMode",
               "IsRunningUnattended", "IsSafeModeEnabled", "IsSkinned", "CommandWindowCaptureEnabled", "SendWriteToConsole", "InCommand", "CommandPrompt",
               "CommandHistoryWindowText", "LicenseExpires", "IsEvaluation", "IsPreRelease", "IsLicenseValidated", "IsCloudZooNode", "IsInternetAccessAllowed",
               "IsRhinoMCPAllowed", "IsRhinoAIToolsAllowed", "IsOnMainThread", "CanSave", "UpdatesAndStatisticsStatus", "ValidationGracePeriodDaysLeft",
               "DaysUntilExpiration", "IsClosing", "IsExiting", "InvokeRequired",
           }
           select $"P:Rhino.RhinoApp.{state}",
    ]);

    internal ImmutableArray<ISymbol> InvokeRequired { get; } = host.Members("P:Rhino.RhinoApp.InvokeRequired");

    internal ImmutableArray<ISymbol> IsOnMainThread { get; } = host.Members("P:Rhino.RhinoApp.IsOnMainThread");

    internal ImmutableArray<ISymbol> PartlyUnattended { get; } = host.Members("P:Rhino.RhinoApp.IsRunningHeadless", "P:Rhino.RhinoApp.IsRunningBatchMode");

    internal ImmutableArray<ISymbol> Unattended { get; } = host.Members("P:Rhino.RhinoApp.IsRunningUnattended");

    internal ImmutableArray<ISymbol> Modals { get; } = [
        .. host.Members(
            "O:Eto.Forms.Dialog.ShowModal", "O:Eto.Forms.Dialog.ShowModalAsync", "O:Eto.Forms.Dialog`1.ShowModal", "O:Eto.Forms.Dialog`1.ShowModalAsync",
            "O:Eto.Forms.CommonDialog.ShowDialog", "O:Eto.Forms.MessageBox.Show",
            "O:Grasshopper2.UI.ErrorFeedback.Error.ShowModal", "O:Rhino.Runtime.Notifications.Notification.ShowModal"),
        .. host.Type("T:Rhino.UI.Dialogs")?.GetMembers().Where(static member =>
            member is IMethodSymbol { MethodKind: MethodKind.Ordinary } && member.Name.StartsWith("Show", StringComparison.Ordinal)) ?? [],
    ];

    internal ImmutableArray<ISymbol> SharedInstances { get; } = [
        .. from owner in host.Members(
               "T:Eto.Drawing.SystemFonts", "T:Eto.Drawing.Fonts", "T:Eto.Drawing.Brushes", "T:Eto.Drawing.Pens", "T:Eto.Drawing.SystemIcons", "T:Eto.Forms.Cursors")
               .OfType<INamedTypeSymbol>()
           from member in owner.GetMembers()
           where (member switch {
               IMethodSymbol { MethodKind: MethodKind.Ordinary } method => method.ReturnType,
               IPropertySymbol property => property.Type,
               _ => null,
           })?.AllInterfaces.Any(static contract => contract.SpecialType is SpecialType.System_IDisposable) is true
           select member,
        .. host.Members(
            "M:Rhino.Render.PostEffects.PostEffectChannel.CPU",
            "M:Grasshopper2.Eto.Drawing.StandardFonts.Sans(Grasshopper2.Eto.Drawing.FontSize,Eto.Drawing.FontStyle)",
            "M:Grasshopper2.Eto.Drawing.StandardFonts.Mono(Grasshopper2.Eto.Drawing.FontSize,Eto.Drawing.FontStyle)",
            "P:Grasshopper2.Extensions.BrushExtensionMethods.ChequerTexture"),
    ];

    // --- [HOSTS]

    internal ImmutableArray<ISymbol> MacTests { get; } = host.Members(
        "M:System.OperatingSystem.IsMacOS", "P:Rhino.Runtime.HostUtils.RunningOnOSX", "P:Eto.Platform.IsMac", "P:Eto.OperatingSystemPlatform.IsMac");

    internal ImmutableArray<ISymbol> OtherTests { get; } = [
        .. host.Type(typeof(OperatingSystem))?.GetMembers()
            .Where(static member => member is IMethodSymbol { IsStatic: true, ReturnType.SpecialType: SpecialType.System_Boolean, Parameters: var versions }
                && versions.All(static version => version.Type.SpecialType is SpecialType.System_Int32))
            .Except(host.Members("M:System.OperatingSystem.IsMacOS", "O:System.OperatingSystem.IsMacOSVersionAtLeast"), SymbolEqualityComparer.Default) ?? [],
        .. host.Members(
            "P:Rhino.Runtime.HostUtils.RunningOnWindows", "P:Rhino.Runtime.HostUtils.RunningOnLinux", "P:Rhino.Runtime.HostUtils.RunningOniOS",
            "P:Eto.Platform.IsWpf", "P:Eto.Platform.IsWinForms", "P:Eto.OperatingSystemPlatform.IsWindows", "P:Eto.OperatingSystemPlatform.IsLinux"),
    ];

    internal INamedTypeSymbol? SupportedPlatform { get; } = host.Type("T:System.Runtime.Versioning.SupportedOSPlatformAttribute");

    internal INamedTypeSymbol? UnsupportedPlatform { get; } = host.Type("T:System.Runtime.Versioning.UnsupportedOSPlatformAttribute");

    internal ImmutableArray<ISymbol> AspectRestores { get; } = host.Members("O:Rhino.DocObjects.Tables.NamedViewTable.RestoreWithAspectRatio");

    internal ImmutableArray<ISymbol> FloatingViews { get; } = host.Members("P:Rhino.Display.RhinoView.Floating");

    internal ImmutableArray<ISymbol> DocumentOpens { get; } = host.Members(
        "M:Rhino.RhinoDoc.Open(System.String,System.Boolean@)", "M:Rhino.RhinoDoc.OpenInteractive(System.String,System.Boolean@)");

    internal ImmutableArray<ISymbol> CommandLines { get; } = host.Members("O:System.Environment.GetCommandLineArgs");

    internal ImmutableArray<ISymbol> PlugInLoads { get; } = host.Members("M:Rhino.PlugIns.PlugIn.LoadPlugIn(System.String,System.Guid@)");

    internal ImmutableArray<ISymbol> PlugInSuccesses { get; } = host.Members(
        "F:Rhino.PlugIns.LoadPlugInResult.Success", "F:Rhino.PlugIns.LoadPlugInResult.SuccessAlreadyLoaded");

    // --- [DISPLAY]

    internal ImmutableArray<ISymbol> ModeOverrides { get; } = host.Members("O:Rhino.DocObjects.ObjectAttributes.SetDisplayModeOverride");

    internal ImmutableArray<ISymbol> CameraLocations { get; } = host.Members(
        "O:Rhino.Display.RhinoViewport.SetCameraLocation", "O:Rhino.Display.RhinoViewport.SetCameraLocations", "O:Rhino.DocObjects.ViewportInfo.SetCameraLocation");

    internal ImmutableArray<ISymbol> TwoPointProjections { get; } = host.Members(
        "O:Rhino.Display.RhinoViewport.ChangeToTwoPointPerspectiveProjection", "O:Rhino.DocObjects.ViewportInfo.ChangeToTwoPointPerspectiveProjection");

    internal ImmutableArray<ISymbol> MainViewport { get; } = host.Members("P:Rhino.Display.RhinoView.MainViewport");

    internal ImmutableArray<ISymbol> DrawPipeline { get; } = host.Members("P:Rhino.Display.DrawEventArgs.Display");

    internal ImmutableArray<ISymbol> BeforeDraw { get; } = host.Members("O:Rhino.Display.DisplayConduit.PreDrawObjects");

    internal ImmutableArray<ISymbol> AfterDraw { get; } = host.Members("O:Rhino.Display.DisplayConduit.PostDrawObjects");

    internal ImmutableDictionary<ISymbol, ISymbol> ClosingMembers { get; } = (
        from open in host.Members(
            "O:Rhino.Display.DisplayPipeline.PushModelTransform", "O:Rhino.Display.DisplayPipeline.PushDepthTesting", "O:Rhino.Display.DisplayPipeline.PushDepthWriting",
            "O:Rhino.Display.DisplayPipeline.PushClipTesting", "O:Rhino.Display.DisplayPipeline.PushCullFaceMode", "O:Rhino.Display.DisplayPipeline.Push2dProjection",
            "O:Rhino.Runtime.ViewCaptureWriter.PushClipPath", "O:Rhino.FileIO.TextLog.PushIndent", "O:Rhino.Render.RenderContent.BeginChange",
            "O:Rhino.Render.RenderContent.BeginCreateDynamicFields",
            "O:Rhino.Render.PostEffects.PostEffect.BeginChange", "O:Rhino.Render.RenderMaterialTable.BeginChange", "O:Rhino.Render.RenderEnvironmentTable.BeginChange",
            "O:Rhino.Render.RenderTextureTable.BeginChange", "O:Rhino.RhinoDoc.BeginUndoRecord", "O:Rhino.FileIO.BinaryArchiveWriter.BeginWrite3dmChunk",
            "O:Rhino.FileIO.BinaryArchiveReader.BeginRead3dmChunk", "P:Rhino.DocObjects.Tables.ViewTable.RedrawEnabled", "P:Rhino.RhinoDoc.UndoRecordingEnabled",
            "O:Rhino.Display.RhinoViewport.PushViewProjection", "O:Rhino.Display.RhinoViewport.PushConstructionPlane",
            "O:Rhino.Display.RhinoView.BeginDynamicViewChange", "P:Grasshopper2.Doc.SolutionServer.EnableSolutions")
        let name = open.Name switch {
            "Push2dProjection" => "PopProjection",
            ['P', 'u', 's', 'h', .. var suffix] => $"Pop{suffix}",
            ['B', 'e', 'g', 'i', 'n', .. var suffix] => $"End{suffix}",
            _ => open.Name,
        }
        from close in open.ContainingType.GetMembers(name)
        where close.Kind == open.Kind
        select (Open: open, Close: close)).ToImmutableDictionary(static pair => pair.Open, static pair => pair.Close, SymbolEqualityComparer.Default);

    internal ImmutableArray<ISymbol> Streams { get; } = host.Members("T:Rhino.FileIO.TextLog", "T:Rhino.FileIO.BinaryArchiveWriter", "T:Rhino.FileIO.BinaryArchiveReader");

    internal IMethodSymbol? EndEncoding { get; } = host.Members("M:Metal.IMTLCommandEncoder.EndEncoding").OfType<IMethodSymbol>().FirstOrDefault();

    internal ImmutableArray<ISymbol> Encoders { get; } = [
        .. from encoder in host.Members("T:Metal.IMTLCommandEncoder")
           from owner in host.Members("T:Metal.IMTLCommandBuffer", "T:Metal.IMTLParallelRenderCommandEncoder", "T:Metal.MTLCommandBuffer_Extensions").OfType<INamedTypeSymbol>()
           from member in owner.GetMembers()
           where member is IPropertySymbol or IMethodSymbol { MethodKind: MethodKind.Ordinary } && MemberType(member)?.AllInterfaces.Any(contract => IsSame(contract, encoder)) is true
           select member,
    ];

    // --- [GEOMETRY]

    internal ILookup<ISymbol, ISymbol> RenumberingEdits { get; } = (
        from row in s_renumberingEdits
        from index in host.Members(row.Index)
        from edit in host.Members(row.Edits)
        select (Index: index, Edit: edit)).ToLookup(static pair => pair.Index, static pair => pair.Edit, SymbolEqualityComparer.Default);

    internal ImmutableArray<ISymbol> OptionalCompactions { get; } = host.Members(
        "O:Rhino.Geometry.Brep.Join", "O:Rhino.Geometry.Brep.JoinEdges", "M:Rhino.Geometry.Collections.BrepFaceList.SplitKinkyFaces(System.Double,System.Boolean)",
        "M:Rhino.Geometry.Collections.BrepEdgeList.RemoveNakedMicroEdges(System.Double,System.Boolean)");

    internal ImmutableArray<ISymbol> Removals { get; } = host.Members(
        "M:Rhino.DocObjects.Tables.NamedViewTable.Delete(System.Int32)", "O:Rhino.Geometry.Collections.BrepFaceList.RemoveAt",
        "O:Rhino.Geometry.Collections.MeshFaceList.RemoveAt", "M:Rhino.Geometry.Collections.MeshVertexList.Remove(System.Int32,System.Boolean)");

    internal ImmutableArray<ISymbol> FailedCollapses { get; } = host.Members("O:Rhino.Geometry.Mesh.CollapseFacesByEdgeLength");

    internal ImmutableArray<ISymbol> UnsetValues { get; } = [
        .. host.Members("F:Rhino.RhinoMath.UnsetValue", "F:Rhino.RhinoMath.UnsetSingle", "F:Rhino.RhinoMath.UnsetIntIndex"),
        .. host.Type("T:Rhino.Geometry.Point3d")?.ContainingNamespace.GetTypeMembers().Where(static type => type.TypeKind is TypeKind.Struct)
            .SelectMany(static type => type.GetMembers("Unset").Where(member => member.IsStatic && IsSame(type, MemberType(member)))) ?? [],
    ];

    internal ImmutableArray<ISymbol> UnsetResults { get; } = host.Members(
        "P:Rhino.Geometry.Interval.Min", "P:Rhino.Geometry.Interval.Max", "O:Rhino.Geometry.Interval.ParameterAt", "M:Rhino.Geometry.Interval.NormalizedParameterAt(System.Double)",
        "M:Rhino.Geometry.Vector3d.VectorAngle(Rhino.Geometry.Vector3d,Rhino.Geometry.Vector3d)",
        "M:Rhino.Geometry.Vector3d.VectorAngle(Rhino.Geometry.Vector3d,Rhino.Geometry.Vector3d,Rhino.Geometry.Plane)",
        "M:Rhino.Geometry.Arc.ClosestParameter(Rhino.Geometry.Point3d)", "P:Rhino.Geometry.Box.Area", "P:Rhino.Geometry.Box.Volume");

    internal ImmutableArray<ISymbol> ValidityProperties { get; } = host.Members("P:Rhino.Geometry.Interval.IsValid", "P:Rhino.Geometry.Box.IsValid", "P:Rhino.Geometry.Point3d.IsValid");

    internal ImmutableArray<ISymbol> UnsetPoints { get; } = host.Members(
        "M:Rhino.Geometry.Brep.ClosestPoint(Rhino.Geometry.Point3d)", "M:Rhino.Geometry.Mesh.ClosestPoint(Rhino.Geometry.Point3d)",
        "M:Rhino.Geometry.SubD.ClosestPoint(Rhino.Geometry.Point3d)", "M:Rhino.Geometry.Curve.PointAtLength(System.Double)",
        "M:Rhino.Geometry.Curve.PointAtNormalizedLength(System.Double)");

    internal ImmutableArray<ISymbol> PointDistances { get; } = host.Members(
        "M:Rhino.Geometry.Point3d.DistanceTo(Rhino.Geometry.Point3d)", "M:Rhino.Geometry.Point3d.DistanceToSquared(Rhino.Geometry.Point3d)");

    internal ImmutableArray<ISymbol> ReductionObservers { get; } = host.Members(
        "P:Rhino.Geometry.ReduceMeshParameters.CancelToken", "P:Rhino.Geometry.ReduceMeshParameters.ProgressReporter");

    internal ImmutableArray<ISymbol> Sweeps { get; } = host.Members(
        "O:Rhino.Geometry.SweepOneRail.PerformSweep", "O:Rhino.Geometry.SweepOneRail.PerformSweepRefit", "O:Rhino.Geometry.SweepOneRail.PerformSweepRebuild",
        "O:Rhino.Geometry.SweepTwoRail.PerformSweep", "O:Rhino.Geometry.SweepTwoRail.PerformSweepRefit", "O:Rhino.Geometry.SweepTwoRail.PerformSweepRebuild");

    internal ImmutableArray<ISymbol> SweepTolerances { get; } = host.Members(
        "P:Rhino.Geometry.SweepOneRail.SweepTolerance", "P:Rhino.Geometry.SweepOneRail.AngleToleranceRadians",
        "P:Rhino.Geometry.SweepTwoRail.SweepTolerance", "P:Rhino.Geometry.SweepTwoRail.AngleToleranceRadians");

    internal ImmutableArray<ISymbol> LegacySweeper { get; } = host.Members("P:Rhino.Geometry.SweepTwoRail.UseLegacySweeper");

    internal ImmutableArray<ISymbol> RailSweeps => field.IsDefault ? field = [.. Sweeps.Where(sweep => LegacySweeper.Any(legacy => IsSame(legacy.ContainingType, sweep.ContainingType)))] : field;

    internal ImmutableArray<(ImmutableArray<ISymbol> Outputs, ImmutableArray<ISymbol> Requests)> MeshReports { get; } = [
        (host.Members("P:Rhino.Geometry.MeshSplitOptions.OpenCutEnds"), host.Members("P:Rhino.Geometry.MeshSplitOptions.RequestOpenCutEnds")),
        (host.Members("P:Rhino.Geometry.MeshBooleanOptions.UnmergedResultPairs",
            "P:Rhino.Geometry.MeshBooleanOptions.OpenResults", "P:Rhino.Geometry.MeshBooleanOptions.FailedInputPairs"),
            host.Members("P:Rhino.Geometry.MeshBooleanOptions.RequestReport")),
    ];

    internal ImmutableArray<ISymbol> GeometryEdits
        => field.IsDefault
            ? field = [
                .. host.Members([
                    .. from row in s_geometryEdits
                       from edit in row.Edits
                       select $"O:Rhino.Geometry.{row.Owner}.{edit}",
                    "M:Rhino.Geometry.Surface.Extend(System.Int32,Rhino.Geometry.Interval)",
                ]),
                .. ComponentEdits,
            ]
            : field;

    internal ImmutableArray<ISymbol> Components { get; } = host.Members([.. s_componentEdits.Select(static row => $"T:Rhino.Geometry.Collections.{row.Owner}")]);

    internal ImmutableArray<ISymbol> ComponentEdits { get; } = host.Members([
        .. from row in s_componentEdits
           from edit in row.Edits
           select $"O:Rhino.Geometry.Collections.{row.Owner}.{edit}",
    ]);

    internal ImmutableHashSet<ISymbol> NullResults => field ??= [with(SymbolEqualityComparer.Default), .. host.Members([.. host.Rows(nameof(NullResults)).Select(static row => row[0])])];

    internal ImmutableArray<ISymbol> EmptyResults { get; } = host.Members("O:Rhino.Geometry.Curve.JoinCurves");

    internal ImmutableArray<ISymbol> MissingIndexes { get; } = host.Members(
        "O:Grasshopper2.Geometry.SpatialTree.SpatialTree`1.NearestItem", "O:Grasshopper2.Geometry.SpatialTree.SpatialTree`1.FurthestItem");

    // --- [OPERATIONS]

    internal bool IsControlMember(ISymbol member) => Control is { } control && !member.IsStatic && InheritsFrom(member.ContainingType, control);

    internal bool IsThreadBound(ISymbol member) => IsControlMember(member) || IsOneOf(member, ThreadBound);

    internal bool IsInterfaceType(ITypeSymbol? type)
        => type?.ContainingNamespace is { } container && ContainingSymbols(host.Compilation.GetCompilationNamespace(container)).Any(ancestor => IsSame(ancestor, _interface));

    internal bool IsBackground(ISymbol member) => IsOneOf(member, Backgrounds) || IsOneOf(member, Concurrency);

    internal bool IsScript(ISymbol member) => IsOneOf(member, Scripts) || IsOneOf(member, MenuScripts);

    internal bool IsObjectEdit(ISymbol member) => IsOneOf(member, ObjectEdits) || IsOneOf(member, Commits);

    internal bool IsDocumentEdit(ISymbol member) => IsObjectEdit(member) || IsOneOf(member, TableEdits) || IsScript(member);

    internal static IOperation? SourceCollection(IOperation element)
        => element switch {
            IArrayElementReferenceOperation read => read.ArrayReference,
            IVariableDeclaratorOperation { Parent: IForEachLoopOperation loop } => loop.Collection,
            _ => null,
        };

    internal static ImmutableArray<IOperation> InitializedElements(IOperation collection)
        => collection switch {
            ICollectionExpressionOperation { Elements: var elements } => elements,
            IArrayCreationOperation { Initializer.ElementValues: var elements } => elements,
            _ => [],
        };

    internal static bool IsCaught(IOperation operation)
        => FirstAncestor<ITryOperation>(operation, attempt => !attempt.Catches.IsEmpty && attempt.Body.Syntax.Span.Contains(operation.Syntax.Span)) is not null;

    internal static bool HasOverride(ITypeSymbol? type, ImmutableArray<ISymbol> members)
        => BaseTypesAndSelf(type).SelectMany(static ancestor => ancestor.GetMembers())
            .Any(member => member.IsOverride && OverriddenMembersAndSelf(member).Any(overridden => IsOneOf(overridden, members)));
}

internal sealed class EffectSdk(CompilationStart host) {
    internal ImmutableArray<ISymbol> EffectLifts { get; } = host.Members("O:LanguageExt.IO.lift", "O:LanguageExt.IO.pure");

    internal ImmutableArray<ISymbol> Sequences { get; } = [
        .. from lower in new[] { host.Type("T:LanguageExt.Lower") }
           from method in host.Members("O:LanguageExt.IOExtensions.op_RightShift").OfType<IMethodSymbol>()
           where method.Parameters is [_, { Type: var next }] && !IsSame(next, lower)
           select method,
    ];

    internal ImmutableArray<ISymbol> Binds { get; } = host.Members(
        "O:LanguageExt.IO`1.Bind", "O:LanguageExt.IO`1.SelectMany", "O:LanguageExt.IOExtensions.SelectMany", "O:LanguageExt.MonadExtensions.Bind",
        "O:LanguageExt.MonadExtensions.SelectMany");

    internal ImmutableArray<ISymbol> UninterruptibleScopes { get; } = host.Members("O:LanguageExt.Prelude.uninterruptible", "O:LanguageExt.IO`1.Uninterruptible");

    internal INamedTypeSymbol? Unit { get; } = host.Type("T:LanguageExt.Unit");

    internal ImmutableArray<ISymbol> Uses { get; } = host.Members("O:LanguageExt.Prelude.use");

    private ImmutableArray<ISymbol> Finalizers { get; } = [
        .. host.Members("O:LanguageExt.Traits.Final`1.Finally", "O:LanguageExt.Traits.FinalExtensions.Finally"),
        .. host.Members(MemberRole.Cleanup),
    ];

    internal bool IsReleaseArgument(IInvocationOperation call, IParameterSymbol parameter)
        => (IsOneOf(call.TargetMethod, Uses) && parameter.Ordinal is 1)
        || (IsOneOf(call.TargetMethod, Finalizers) && parameter.Ordinal == call.TargetMethod.Parameters.Length - 1);
}
