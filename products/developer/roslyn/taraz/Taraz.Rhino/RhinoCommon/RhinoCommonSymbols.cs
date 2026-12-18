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

    private static readonly ImmutableArray<(string Command, ImmutableArray<string> Members)> s_scriptedCommands = [
        ("Export", ["O:Rhino.RhinoDoc.ExportSelected", "O:Rhino.RhinoDoc.Export"]),
        ("Import", ["O:Rhino.RhinoDoc.Import"]),
        ("Save", ["O:Rhino.RhinoDoc.Save"]),
        ("SaveAs", ["O:Rhino.RhinoDoc.SaveAs"]),
        ("Purge", ["O:Rhino.RhinoDoc.Purge"]),
        ("Undo", ["O:Rhino.RhinoDoc.Undo"]),
        ("Redo", ["O:Rhino.RhinoDoc.Redo"]),
        ("SelNone", ["O:Rhino.DocObjects.Tables.ObjectTable.UnselectAll"]),
        ("Zoom Extents", ["O:Rhino.Display.RhinoViewport.ZoomExtents"]),
        ("Zoom Selected", ["O:Rhino.Display.RhinoViewport.ZoomExtentsSelected"]),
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

    private static readonly ImmutableArray<string> s_nativeStates = [
        "SdkVersion", "SdkServiceRelease", "ExeVersion", "ExeServiceRelease", "BuildDate", "VersionControlRevision", "SerialNumber", "LicenseUserName",
        "LicenseUserOrganization", "InstallationTypeString", "Name", "NodeType", "InstallationType", "SchemeName", "CheckNewObject", "Rhino2Id", "Rhino3Id",
        "Rhino4Id", "Rhino5Id", "Rhino6Id", "Rhino7Id", "CurrentRhinoId", "IsParentDesktop", "IsRunningAutomated", "IsRunningHeadless", "IsRunningBatchMode",
        "IsRunningUnattended", "IsSafeModeEnabled", "IsSkinned", "CommandWindowCaptureEnabled", "SendWriteToConsole", "InCommand", "CommandPrompt",
        "CommandHistoryWindowText", "LicenseExpires", "IsEvaluation", "IsPreRelease", "IsLicenseValidated", "IsCloudZooNode", "IsInternetAccessAllowed",
        "IsRhinoMCPAllowed", "IsRhinoAIToolsAllowed", "IsOnMainThread", "CanSave", "UpdatesAndStatisticsStatus", "ValidationGracePeriodDaysLeft",
        "DaysUntilExpiration", "IsClosing", "IsExiting", "InvokeRequired",
    ];

    private INamespaceSymbol? InterfaceNamespace => field ??= host.Type("T:Rhino.UI.Dialogs") is { ContainingNamespace: var container } ? host.Compilation.GetCompilationNamespace(container) : null;

    private INamedTypeSymbol? Variant => field ??= host.Type("T:Rhino.Render.Variant");

    private INamedTypeSymbol? Disposable => field ??= host.Type(typeof(IDisposable));

    private INamedTypeSymbol? Convertible => field ??= host.Type(typeof(IConvertible));

    // --- [TYPES]

    internal INamedTypeSymbol? Document => field ??= host.Type("T:Rhino.RhinoDoc");

    internal INamedTypeSymbol? App => field ??= host.Type("T:Rhino.RhinoApp");

    internal INamedTypeSymbol? PlugIn => field ??= host.Type("T:Rhino.PlugIns.PlugIn");

    internal INamedTypeSymbol? CommandStyle => field ??= host.Type("T:Rhino.Commands.CommandStyleAttribute");

    internal INamedTypeSymbol? RhinoObject => field ??= host.Type("T:Rhino.DocObjects.RhinoObject");

    internal INamedTypeSymbol? Geometry => field ??= host.Type("T:Rhino.Geometry.GeometryBase");

    internal INamedTypeSymbol? Conduit => field ??= host.Type("T:Rhino.Display.DisplayConduit");

    internal INamedTypeSymbol? Control => field ??= host.Type("T:Eto.Forms.Control");

    // --- [DOCUMENTS]

    internal ImmutableArray<ISymbol> ActiveDocument => field.IsDefault ? field = host.Members("P:Rhino.RhinoDoc.ActiveDoc") : field;

    internal ImmutableArray<ISymbol> Equalities
        => field.IsDefault
            ? field = host.Members(
                "M:System.Object.ReferenceEquals(System.Object,System.Object)", "M:System.Object.Equals(System.Object,System.Object)",
                "M:System.Object.Equals(System.Object)", "M:System.IEquatable`1.Equals(`0)")
            : field;

    internal ImmutableArray<ISymbol> MainWindow => field.IsDefault ? field = host.Members("P:Rhino.UI.RhinoEtoApp.MainWindow") : field;

    internal ImmutableArray<ISymbol> DocumentWindow => field.IsDefault ? field = host.Members("O:Rhino.UI.RhinoEtoApp.MainWindowForDocument") : field;

    internal ImmutableArray<ISymbol> Serials => field.IsDefault ? field = host.Members("P:Rhino.RhinoDoc.RuntimeSerialNumber") : field;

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

    internal ImmutableArray<ISymbol> Headless => field.IsDefault ? field = host.Members("O:Rhino.RhinoDoc.CreateHeadless", "O:Rhino.RhinoDoc.OpenHeadless") : field;

    internal ImmutableArray<ISymbol> Objects => field.IsDefault ? field = host.Members("P:Rhino.RhinoDoc.Objects") : field;

    internal ImmutableArray<ISymbol> RuntimeData => field.IsDefault ? field = host.Members("P:Rhino.RhinoDoc.RuntimeData") : field;

    internal ImmutableArray<ISymbol> ObjectStates => field.IsDefault ? field = host.Members("P:Rhino.DocObjects.RhinoObject.Attributes", "P:Rhino.DocObjects.RhinoObject.Geometry") : field;

    internal ImmutableArray<ISymbol> Commits
        => field.IsDefault
            ? field = host.Members("O:Rhino.DocObjects.RhinoObject.CommitChanges", "O:Rhino.DocObjects.Tables.ObjectTable.ModifyAttributes", "O:Rhino.DocObjects.Tables.ObjectTable.Replace")
            : field;

    // --- [COMMANDS]

    internal ImmutableArray<ISymbol> RunCommand => field.IsDefault ? field = host.Members("M:Rhino.Commands.Command.RunCommand(Rhino.RhinoDoc,Rhino.Commands.RunMode)") : field;

    internal IFieldSymbol? ScriptRunner => field ??= host.Members("F:Rhino.Commands.Style.ScriptRunner").OfType<IFieldSymbol>().FirstOrDefault();

    internal ImmutableArray<ISymbol> Scripts => field.IsDefault ? field = host.Members("O:Rhino.RhinoApp.RunScript") : field;

    internal ImmutableArray<ISymbol> MenuScripts => field.IsDefault ? field = host.Members("O:Rhino.RhinoApp.RunMenuScript") : field;

    internal ImmutableDictionary<string, ImmutableArray<ISymbol>> ScriptedCommands
        => field ??= s_scriptedCommands.ToImmutableDictionary(static row => row.Command, row => host.Members(row.Members), StringComparer.OrdinalIgnoreCase);

    internal ImmutableArray<ISymbol> Deletions => field.IsDefault ? field = host.Members("E:Rhino.RhinoDoc.DeleteRhinoObject") : field;

    internal ImmutableArray<ISymbol> Inputs
        => field.IsDefault
            ? field = host.Members(
                "O:Rhino.UI.UserInterfaceObjectBase.OnMouseDown", "O:Rhino.UI.UserInterfaceObjectBase.OnMouseUp", "O:Rhino.UI.UserInterfaceObjectBase.OnMouseMove",
                "O:Rhino.UI.UserInterfaceObjectBase.OnMouseClick", "O:Rhino.UI.UserInterfaceObjectBase.OnMouseDoubleClick", "O:Rhino.UI.RotationGripUserInterfaceObject.OnRotationDrag",
                "O:Rhino.UI.GripUserInterfaceObject.OnDrag", "O:Rhino.UI.UserInterfaceSlider.OnValueChanged", "O:Rhino.UI.UserInterfaceCheckBox.OnCheckedChanged",
                "O:Rhino.UI.UserInterfaceRadioButton.OnCheckedChanged", "O:Rhino.UI.UserInterfaceDropDown.OnSelectedIndexChanged", "O:Rhino.UI.UserInterfaceTextBox.OnTextChanged",
                "O:Rhino.UI.UserInterfaceTextBox.OnTextCommitted")
            : field;

    internal ImmutableArray<ISymbol> InputEvents
        => field.IsDefault
            ? field = host.Members(
                "E:Rhino.UI.UserInterfaceButton.Click", "E:Rhino.UI.UserInterfaceSlider.ValueChanged", "E:Rhino.UI.UserInterfaceCheckBox.CheckedChanged",
                "E:Rhino.UI.UserInterfaceRadioButton.CheckedChanged", "E:Rhino.UI.UserInterfaceDropDown.SelectedIndexChanged", "E:Rhino.UI.UserInterfaceTextBox.TextChanged",
                "E:Rhino.UI.UserInterfaceTextBox.TextCommitted")
            : field;

    internal ImmutableArray<ISymbol> RecordedInputs => field.IsDefault ? field = host.Members("O:Rhino.UI.UserInterfaceObjectBase.OnRunCommand") : field;

    internal ImmutableArray<ISymbol> UndoRecords => field.IsDefault ? field = host.Members("O:Rhino.RhinoDoc.BeginUndoRecord") : field;

    internal ImmutableArray<ISymbol> ObjectEdits
        => field.IsDefault ? field = host.Members([.. s_objectEdits.Select(static edit => $"O:Rhino.DocObjects.Tables.ObjectTable.{edit}")]) : field;

    internal ImmutableArray<ISymbol> TableEdits
        => field.IsDefault
            ? field = [
                .. from row in s_tableEdits
                   from name in row.Edits
                   from edit in host.Members($"O:Rhino.DocObjects.Tables.{row.Table}.{name}")
                   select edit,
            ]
            : field;

    // --- [THREADS]

    internal ImmutableArray<ISymbol> BlockingDispatchers => field.IsDefault ? field = host.Members("O:Rhino.RhinoApp.InvokeAndWait", "O:Eto.Forms.Application.Invoke") : field;

    internal ImmutableArray<ISymbol> AwaitableDispatchers => field.IsDefault ? field = host.Members("O:Eto.Forms.Application.InvokeAsync") : field;

    internal ImmutableArray<ISymbol> AsynchronousDispatchers => field.IsDefault ? field = [.. AwaitableDispatchers, .. host.Members("O:Eto.Forms.Application.AsyncInvoke")] : field;

    internal ImmutableArray<ISymbol> Dispatchers => field.IsDefault ? field = [.. BlockingDispatchers, .. AsynchronousDispatchers, .. host.Members("O:Rhino.RhinoApp.InvokeOnUiThread")] : field;

    internal ImmutableArray<ISymbol> Waits
        => field.IsDefault
            ? field = host.Members(
                "O:System.Threading.Tasks.Task.Wait", "P:System.Threading.Tasks.Task`1.Result", "O:System.Runtime.CompilerServices.TaskAwaiter.GetResult",
                "O:System.Runtime.CompilerServices.TaskAwaiter`1.GetResult", "O:System.Runtime.CompilerServices.ConfiguredTaskAwaitable.ConfiguredTaskAwaiter.GetResult",
                "O:System.Runtime.CompilerServices.ConfiguredTaskAwaitable`1.ConfiguredTaskAwaiter.GetResult")
            : field;

    internal ImmutableArray<ISymbol> Awaiters
        => field.IsDefault
            ? field = host.Members(
                "O:System.Threading.Tasks.Task.GetAwaiter", "O:System.Threading.Tasks.Task`1.GetAwaiter",
                "O:System.Threading.Tasks.Task.ConfigureAwait", "O:System.Threading.Tasks.Task`1.ConfigureAwait",
                "O:System.Runtime.CompilerServices.ConfiguredTaskAwaitable.GetAwaiter", "O:System.Runtime.CompilerServices.ConfiguredTaskAwaitable`1.GetAwaiter")
            : field;

    internal ImmutableArray<ISymbol> Disposals => field.IsDefault ? field = host.Members("M:System.IDisposable.Dispose", "M:System.IAsyncDisposable.DisposeAsync") : field;

    internal ImmutableArray<ISymbol> Backgrounds
        => field.IsDefault
            ? field = [
                .. host.Members(
                    $"O:{typeof(Task).FullName}.{nameof(Task.Run)}",
                    $"O:{typeof(TaskFactory).FullName}.{nameof(TaskFactory.StartNew)}",
                    $"O:{typeof(TaskFactory<>).FullName}.{nameof(TaskFactory<>.StartNew)}",
                    $"O:{typeof(ThreadPool).FullName}.{nameof(ThreadPool.QueueUserWorkItem)}",
                    $"O:{typeof(ThreadPool).FullName}.{nameof(ThreadPool.UnsafeQueueUserWorkItem)}",
                    $"O:{typeof(ThreadPool).FullName}.{nameof(ThreadPool.RegisterWaitForSingleObject)}",
                    $"O:{typeof(ThreadPool).FullName}.{nameof(ThreadPool.UnsafeRegisterWaitForSingleObject)}"),
                .. host.Type(typeof(Thread))?.InstanceConstructors ?? [],
            ]
            : field;

    internal ImmutableArray<ISymbol> Concurrency
        => field.IsDefault
            ? field = host.Members(
                $"O:{typeof(Parallel).FullName}.{nameof(Parallel.For)}", $"O:{typeof(Parallel).FullName}.{nameof(Parallel.ForEach)}",
                $"O:{typeof(Parallel).FullName}.{nameof(Parallel.Invoke)}", "O:System.Threading.Tasks.Parallel.ForAsync", "O:System.Threading.Tasks.Parallel.ForEachAsync",
                $"O:{typeof(Timer).FullName}.#ctor", "O:System.TimeProvider.CreateTimer")
            : field;

    internal ImmutableArray<ISymbol> ThreadBound
        => field.IsDefault
            ? field = host.Members(
                "M:Rhino.Runtime.InProcess.RhinoCore.Run", "M:Rhino.Runtime.InProcess.RhinoCore.RaiseIdle", "M:Rhino.Runtime.InProcess.RhinoCore.DoIdle",
                "M:Rhino.Runtime.InProcess.RhinoCore.DoEvents", "O:Rhino.Runtime.InProcess.RhinoCore.InvokeInHostContext", "M:Rhino.Runtime.Skin.OpenNewDocument(System.String)",
                "M:Eto.Forms.Application.RunIteration",
                "O:Rhino.Display.ViewRecorder.Start", "O:Rhino.Display.ViewRecorder.StartScreenRegion", "O:Rhino.Runtime.Notifications.Notification.ExecuteAssemblyProtectedCode",
                "O:Rhino.Runtime.Notifications.Notification.ShowModal",
                "O:Rhino.Runtime.Notifications.Notification.HideModal", "O:Rhino.Runtime.Notifications.Notification.RemoveMetadata",
                "O:Rhino.Geometry.ClippingDrawingInputs.AddFromDocument", "O:Grasshopper2.Doc.FileUtility.PickNewSaveBackupFolder",
                "P:Grasshopper2.Components.Standard.ConstraintEquations.Network", "P:Grasshopper2.Components.Standard.ConstraintGeometry.Sketch")
            : field;

    internal ImmutableArray<ISymbol> Watchers => field.IsDefault ? field = [.. host.Type("T:Rhino.EventWatcher")?.GetMembers().OfType<IEventSymbol>() ?? []] : field;

    internal ImmutableArray<ISymbol> RunningInRhino => field.IsDefault ? field = host.Members("P:Rhino.Runtime.HostUtils.RunningInRhino") : field;

    internal ImmutableArray<ISymbol> NativeStates => field.IsDefault ? field = host.Members([.. s_nativeStates.Select(static state => $"P:Rhino.RhinoApp.{state}")]) : field;

    internal ImmutableArray<ISymbol> InvokeRequired => field.IsDefault ? field = host.Members("P:Rhino.RhinoApp.InvokeRequired") : field;

    internal ImmutableArray<ISymbol> IsOnMainThread => field.IsDefault ? field = host.Members("P:Rhino.RhinoApp.IsOnMainThread") : field;

    internal ImmutableArray<ISymbol> PartlyUnattended => field.IsDefault ? field = host.Members("P:Rhino.RhinoApp.IsRunningHeadless", "P:Rhino.RhinoApp.IsRunningBatchMode") : field;

    internal ImmutableArray<ISymbol> Unattended => field.IsDefault ? field = host.Members("P:Rhino.RhinoApp.IsRunningUnattended") : field;

    internal ImmutableArray<ISymbol> Modals
        => field.IsDefault
            ? field = [
                .. host.Members(
                    "O:Eto.Forms.Dialog.ShowModal", "O:Eto.Forms.Dialog.ShowModalAsync", "O:Eto.Forms.Dialog`1.ShowModal", "O:Eto.Forms.Dialog`1.ShowModalAsync",
                    "O:Eto.Forms.CommonDialog.ShowDialog", "O:Eto.Forms.MessageBox.Show",
                    "O:Grasshopper2.UI.ErrorFeedback.Error.ShowModal", "O:Rhino.Runtime.Notifications.Notification.ShowModal"),
                .. host.Type("T:Rhino.UI.Dialogs")?.GetMembers().Where(static member =>
                    member is IMethodSymbol { MethodKind: MethodKind.Ordinary } && member.Name.StartsWith("Show", StringComparison.Ordinal)) ?? [],
            ]
            : field;

    // --- [HOSTS]

    internal ImmutableArray<ISymbol> MacTests
        => field.IsDefault
            ? field = host.Members("M:System.OperatingSystem.IsMacOS", "P:Rhino.Runtime.HostUtils.RunningOnOSX", "P:Eto.Platform.IsMac", "P:Eto.OperatingSystemPlatform.IsMac")
            : field;

    internal ImmutableArray<ISymbol> OtherTests
        => field.IsDefault
            ? field = [
                .. host.Type(typeof(OperatingSystem))?.GetMembers()
                    .Where(static member => member is IMethodSymbol { IsStatic: true, ReturnType.SpecialType: SpecialType.System_Boolean, Parameters: var versions }
                        && versions.All(static version => version.Type.SpecialType is SpecialType.System_Int32))
                    .Except(host.Members("M:System.OperatingSystem.IsMacOS", "O:System.OperatingSystem.IsMacOSVersionAtLeast"), SymbolEqualityComparer.Default) ?? [],
                .. host.Members(
                    "P:Rhino.Runtime.HostUtils.RunningOnWindows", "P:Rhino.Runtime.HostUtils.RunningOnLinux", "P:Rhino.Runtime.HostUtils.RunningOniOS",
                    "P:Eto.Platform.IsWpf", "P:Eto.Platform.IsWinForms", "P:Eto.OperatingSystemPlatform.IsWindows", "P:Eto.OperatingSystemPlatform.IsLinux"),
            ]
            : field;

    internal INamedTypeSymbol? SupportedPlatform => field ??= host.Type("T:System.Runtime.Versioning.SupportedOSPlatformAttribute");

    internal INamedTypeSymbol? UnsupportedPlatform => field ??= host.Type("T:System.Runtime.Versioning.UnsupportedOSPlatformAttribute");

    internal ImmutableArray<ISymbol> AspectRestores => field.IsDefault ? field = host.Members("O:Rhino.DocObjects.Tables.NamedViewTable.RestoreWithAspectRatio") : field;

    internal ImmutableArray<ISymbol> FloatingViews => field.IsDefault ? field = host.Members("P:Rhino.Display.RhinoView.Floating") : field;

    internal ImmutableArray<ISymbol> DocumentOpens
        => field.IsDefault ? field = host.Members("M:Rhino.RhinoDoc.Open(System.String,System.Boolean@)", "M:Rhino.RhinoDoc.OpenInteractive(System.String,System.Boolean@)") : field;

    internal ImmutableArray<ISymbol> CommandLines => field.IsDefault ? field = host.Members("O:System.Environment.GetCommandLineArgs") : field;

    internal ImmutableArray<ISymbol> PlugInLoads => field.IsDefault ? field = host.Members("M:Rhino.PlugIns.PlugIn.LoadPlugIn(System.String,System.Guid@)") : field;

    internal ImmutableArray<ISymbol> PlugInSuccesses
        => field.IsDefault ? field = host.Members("F:Rhino.PlugIns.LoadPlugInResult.Success", "F:Rhino.PlugIns.LoadPlugInResult.SuccessAlreadyLoaded") : field;

    // --- [DISPLAY]

    internal ImmutableArray<ISymbol> DrawPipeline => field.IsDefault ? field = host.Members("P:Rhino.Display.DrawEventArgs.Display") : field;

    internal ImmutableArray<ISymbol> BeforeDraw => field.IsDefault ? field = host.Members("O:Rhino.Display.DisplayConduit.PreDrawObjects") : field;

    internal ImmutableArray<ISymbol> AfterDraw => field.IsDefault ? field = host.Members("O:Rhino.Display.DisplayConduit.PostDrawObjects") : field;

    internal ImmutableDictionary<ISymbol, ISymbol> ClosingMembers
        => field ??= (
            from open in host.Members(
                "O:Rhino.Display.DisplayPipeline.PushModelTransform", "O:Rhino.Display.DisplayPipeline.PushDepthTesting", "O:Rhino.Display.DisplayPipeline.PushDepthWriting",
                "O:Rhino.Display.DisplayPipeline.PushClipTesting", "O:Rhino.Display.DisplayPipeline.PushCullFaceMode", "O:Rhino.Display.DisplayPipeline.Push2dProjection",
                "O:Rhino.Runtime.ViewCaptureWriter.PushClipPath", "O:Rhino.FileIO.TextLog.PushIndent", "O:Rhino.Render.RenderContent.BeginChange",
                "O:Rhino.Render.RenderContent.BeginCreateDynamicFields",
                "O:Rhino.Render.PostEffects.PostEffect.BeginChange", "O:Rhino.Render.RenderMaterialTable.BeginChange", "O:Rhino.Render.RenderEnvironmentTable.BeginChange",
                "O:Rhino.Render.RenderTextureTable.BeginChange", "O:Rhino.RhinoDoc.BeginUndoRecord", "O:Rhino.FileIO.BinaryArchiveWriter.BeginWrite3dmChunk",
                "O:Rhino.FileIO.BinaryArchiveReader.BeginRead3dmChunk", "P:Rhino.DocObjects.Tables.ViewTable.RedrawEnabled", "P:Rhino.RhinoDoc.UndoRecordingEnabled",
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

    internal ImmutableArray<ISymbol> Streams
        => field.IsDefault ? field = host.Members("T:Rhino.FileIO.TextLog", "T:Rhino.FileIO.BinaryArchiveWriter", "T:Rhino.FileIO.BinaryArchiveReader") : field;

    internal IMethodSymbol? EndEncoding => field ??= host.Members("M:Metal.IMTLCommandEncoder.EndEncoding").OfType<IMethodSymbol>().FirstOrDefault();

    internal ImmutableArray<ISymbol> Encoders
        => field.IsDefault
            ? field = [
                .. from encoder in host.Members("T:Metal.IMTLCommandEncoder")
                   from owner in host.Members("T:Metal.IMTLCommandBuffer", "T:Metal.IMTLParallelRenderCommandEncoder", "T:Metal.MTLCommandBuffer_Extensions").OfType<INamedTypeSymbol>()
                   from member in owner.GetMembers()
                   where member is IPropertySymbol or IMethodSymbol { MethodKind: MethodKind.Ordinary } && MemberType(member)?.AllInterfaces.Any(contract => IsSame(contract, encoder)) is true
                   select member,
            ]
            : field;

    // --- [GEOMETRY]

    internal ImmutableArray<ISymbol> FailedCollapses => field.IsDefault ? field = host.Members("O:Rhino.Geometry.Mesh.CollapseFacesByEdgeLength") : field;

    internal ImmutableArray<ISymbol> Sweeps
        => field.IsDefault
            ? field = host.Members(
                "O:Rhino.Geometry.SweepOneRail.PerformSweep", "O:Rhino.Geometry.SweepOneRail.PerformSweepRefit", "O:Rhino.Geometry.SweepOneRail.PerformSweepRebuild",
                "O:Rhino.Geometry.SweepTwoRail.PerformSweep", "O:Rhino.Geometry.SweepTwoRail.PerformSweepRefit", "O:Rhino.Geometry.SweepTwoRail.PerformSweepRebuild")
            : field;

    internal ImmutableArray<ISymbol> SweepTolerances
        => field.IsDefault
            ? field = host.Members(
                "P:Rhino.Geometry.SweepOneRail.SweepTolerance", "P:Rhino.Geometry.SweepOneRail.AngleToleranceRadians",
                "P:Rhino.Geometry.SweepTwoRail.SweepTolerance", "P:Rhino.Geometry.SweepTwoRail.AngleToleranceRadians")
            : field;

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

    internal ImmutableArray<ISymbol> Components
        => field.IsDefault ? field = host.Members([.. s_componentEdits.Select(static row => $"T:Rhino.Geometry.Collections.{row.Owner}")]) : field;

    internal ImmutableArray<ISymbol> ComponentEdits
        => field.IsDefault
            ? field = host.Members([
                .. from row in s_componentEdits
                   from edit in row.Edits
                   select $"O:Rhino.Geometry.Collections.{row.Owner}.{edit}",
            ])
            : field;

    internal ImmutableHashSet<ISymbol> NullResults => field ??= [with(SymbolEqualityComparer.Default), .. host.Members([.. host.Rows(nameof(NullResults)).Select(static row => row[0])])];

    internal ImmutableArray<ISymbol> EmptyResults => field.IsDefault ? field = host.Members("O:Rhino.Geometry.Curve.JoinCurves") : field;

    internal ImmutableArray<ISymbol> MissingIndexes
        => field.IsDefault
            ? field = host.Members("O:Grasshopper2.Geometry.SpatialTree.SpatialTree`1.NearestItem", "O:Grasshopper2.Geometry.SpatialTree.SpatialTree`1.FurthestItem")
            : field;

    // --- [OPERATIONS]

    internal bool IsControlMember(ISymbol member) => Control is { } control && !member.IsStatic && InheritsFrom(member.ContainingType, control);

    internal bool IsThreadBound(ISymbol member) => IsControlMember(member) || IsOneOf(member, ThreadBound);

    internal bool IsInterfaceType(ITypeSymbol? type)
        => type?.ContainingNamespace is { } container && ContainingSymbols(host.Compilation.GetCompilationNamespace(container)).Any(ancestor => IsSame(ancestor, InterfaceNamespace));

    internal bool IsBackground(ISymbol member) => IsOneOf(member, Backgrounds) || IsOneOf(member, Concurrency);

    internal bool IsScript(ISymbol member) => IsOneOf(member, Scripts) || IsOneOf(member, MenuScripts);

    internal bool IsObjectEdit(ISymbol member) => IsOneOf(member, ObjectEdits) || IsOneOf(member, Commits);

    internal bool IsDocumentEdit(ISymbol member) => IsObjectEdit(member) || IsOneOf(member, TableEdits) || IsScript(member);

    internal bool ExcludesVariant(ITypeSymbol? type)
        => type is ITypeParameterSymbol parameter
            ? TraverseBreadthFirst<ITypeSymbol>([parameter], static item => item is ITypeParameterSymbol generic ? generic.ConstraintTypes : [], SymbolEqualityComparer.Default)
                .Any(ExcludesConcreteVariant)
            : ExcludesConcreteVariant(type);

    private bool ExcludesConcreteVariant(ITypeSymbol? type)
        => type switch {
            null => false,
            { IsValueType: true } => true,
            { TypeKind: TypeKind.Class or TypeKind.Array or TypeKind.Delegate, SpecialType: not SpecialType.System_Object } => !IsSame(type, Variant),
            { TypeKind: TypeKind.Interface } => !IsSame(type, Disposable) && !IsSame(type, Convertible),
            _ => false,
        };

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
        => members.Any(baseMember => BaseTypesAndSelf(type).SelectMany(ancestor => ancestor.GetMembers(baseMember.Name))
            .Any(member => member.IsOverride && OverriddenMembersAndSelf(member).Any(overridden => IsSame(overridden, baseMember))));
}

internal sealed class EffectSdk(CompilationStart host) {
    private INamedTypeSymbol? Lower => field ??= host.Type("T:LanguageExt.Lower");

    internal ImmutableArray<ISymbol> EffectLifts => field.IsDefault ? field = host.Members("O:LanguageExt.IO.lift", "O:LanguageExt.IO.pure") : field;

    internal ImmutableArray<ISymbol> Sequences
        => field.IsDefault
            ? field = [
                .. from method in host.Members("O:LanguageExt.IOExtensions.op_RightShift").OfType<IMethodSymbol>()
                   where method.Parameters is [_, { Type: var next }] && !IsSame(next, Lower)
                   select method,
            ]
            : field;

    internal ImmutableArray<ISymbol> Binds
        => field.IsDefault
            ? field = host.Members(
                "O:LanguageExt.IO`1.Bind", "O:LanguageExt.IO`1.SelectMany", "O:LanguageExt.IOExtensions.SelectMany", "O:LanguageExt.MonadExtensions.Bind",
                "O:LanguageExt.MonadExtensions.SelectMany")
            : field;

    internal ImmutableArray<ISymbol> UninterruptibleScopes
        => field.IsDefault ? field = host.Members("O:LanguageExt.Prelude.uninterruptible", "O:LanguageExt.IO`1.Uninterruptible") : field;

    internal INamedTypeSymbol? Unit => field ??= host.Type("T:LanguageExt.Unit");

    internal ImmutableArray<ISymbol> Uses => field.IsDefault ? field = host.Members("O:LanguageExt.Prelude.use") : field;

    private ImmutableArray<ISymbol> Finalizers
        => field.IsDefault
            ? field = [
                .. host.Members("O:LanguageExt.Traits.Final`1.Finally", "O:LanguageExt.Traits.FinalExtensions.Finally"),
                .. host.Members(MemberRole.Cleanup),
            ]
            : field;

    internal bool IsReleaseArgument(IInvocationOperation call, IParameterSymbol parameter)
        => (IsOneOf(call.TargetMethod, Uses) && parameter.Ordinal is 1)
        || (IsOneOf(call.TargetMethod, Finalizers) && parameter.Ordinal == call.TargetMethod.Parameters.Length - 1);
}
