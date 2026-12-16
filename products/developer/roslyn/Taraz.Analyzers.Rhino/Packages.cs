using System.Collections.Immutable;
using Microsoft.CodeAnalysis;

namespace Taraz.Analyzers.Rhino;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed record RhinoSdk(Host Host) {
    private static readonly ImmutableArray<string> s_edits = ["Add", "Delete", "Duplicate", "GripUpdate", "Modify", "Replace", "Transform", "Undelete"];
    private static readonly ImmutableArray<string> s_writes = ["Add", "Clear", "Delete", "Remove", "Set", "Transform"];
    private static readonly ImmutableArray<(string Owner, ImmutableArray<string> Edits)> s_shaping = [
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
    private readonly INamedTypeSymbol? _component = Host.Type("T:Grasshopper2.Components.Component");
    private readonly INamespaceSymbol? _interface = Host.Type("T:Rhino.UI.Dialogs") is { ContainingNamespace: var space } ? Host.Compilation.GetCompilationNamespace(space) : null;

    // --- [TYPES]

    internal INamedTypeSymbol? Document { get; } = Host.Type("T:Rhino.RhinoDoc");

    internal INamedTypeSymbol? App { get; } = Host.Type("T:Rhino.RhinoApp");

    internal INamedTypeSymbol? PlugIn { get; } = Host.Type("T:Rhino.PlugIns.PlugIn");

    internal INamedTypeSymbol? Command { get; } = Host.Type("T:Rhino.Commands.Command");

    internal INamedTypeSymbol? CommandStyle { get; } = Host.Type("T:Rhino.Commands.CommandStyleAttribute");

    internal INamedTypeSymbol? RhinoObject { get; } = Host.Type("T:Rhino.DocObjects.RhinoObject");

    internal INamedTypeSymbol? Geometry { get; } = Host.Type("T:Rhino.Geometry.GeometryBase");

    internal INamedTypeSymbol? Conduit { get; } = Host.Type("T:Rhino.Display.DisplayConduit");

    internal INamedTypeSymbol? Panel { get; } = Host.Type("T:Rhino.UI.IPanel");

    internal INamedTypeSymbol? Control { get; } = Host.Type("T:Eto.Forms.Control");

    internal INamedTypeSymbol? Widget { get; } = Host.Type("T:Eto.Widget");

    internal ImmutableArray<INamedTypeSymbol> Draws { get; } = [
        .. Host.Members("T:Rhino.Display.DrawEventArgs", "T:Rhino.Input.Custom.GetPointDrawEventArgs").OfType<INamedTypeSymbol>(),
    ];

    // --- [DOCUMENTS]

    internal ImmutableArray<ISymbol> ActiveDocument { get; } = Host.Members("P:Rhino.RhinoDoc.ActiveDoc");

    internal ImmutableArray<ISymbol> MainWindow { get; } = Host.Members("P:Rhino.UI.RhinoEtoApp.MainWindow");

    internal ImmutableArray<ISymbol> DocumentWindow { get; } = Host.Members("O:Rhino.UI.RhinoEtoApp.MainWindowForDocument");

    internal ImmutableArray<ISymbol> Serials { get; } = Host.Members("P:Rhino.RhinoDoc.RuntimeSerialNumber");

    internal ImmutableDictionary<ISymbol, ImmutableArray<ISymbol>> DocumentOverloads { get; } = Addressed(Host);

    internal ImmutableArray<ISymbol> Headless { get; } = Host.Members("O:Rhino.RhinoDoc.CreateHeadless", "O:Rhino.RhinoDoc.OpenHeadless");

    internal ImmutableArray<ISymbol> Objects { get; } = Host.Members("P:Rhino.RhinoDoc.Objects");

    internal ImmutableDictionary<ISymbol, ImmutableArray<ISymbol>> Tables { get; } = Tabled(Host);

    internal ImmutableArray<ISymbol> Indexes { get; } = Host.Members("P:Rhino.DocObjects.ModelComponent.Index", "P:Rhino.DocObjects.InstanceDefinition.Index");

    internal ImmutableArray<ISymbol> AttributeIndexes { get; } = Host.Members(
        "P:Rhino.DocObjects.ObjectAttributes.LayerIndex", "P:Rhino.DocObjects.ObjectAttributes.LinetypeIndex", "P:Rhino.DocObjects.ObjectAttributes.MaterialIndex");

    internal ImmutableArray<ISymbol> TableProperties => field.IsDefault ? field = [.. Tables.Values.SelectMany(static held => held), .. Objects] : field;

    internal ImmutableArray<ISymbol> IndexSinks
        => field.IsDefault
            ? field = [
                .. TableProperties.OfType<IPropertySymbol>().SelectMany(static table => Bases(table.Type)).SelectMany(static type => type.GetMembers())
                    .Where(static member => (member switch {
                        IMethodSymbol { MethodKind: MethodKind.Ordinary, IsStatic: false, Parameters: var parameters } => parameters,
                        IPropertySymbol { IsIndexer: true, Parameters: var parameters } => parameters,
                        _ => [],
                    }).Any(TableIndex))
                    .Concat(AttributeIndexes).Distinct(SymbolEqualityComparer.Default),
            ]
            : field;

    internal ImmutableArray<ISymbol> ObjectStates { get; } = Host.Members("P:Rhino.DocObjects.RhinoObject.Attributes", "P:Rhino.DocObjects.RhinoObject.Geometry");

    internal ImmutableArray<ISymbol> ObjectGivers { get; } = Host.Members(
        "M:Rhino.DocObjects.ObjRef.Object", "M:Rhino.DocObjects.RhinoObject.FromRuntimeSerialNumber(System.UInt32)");

    internal ImmutableArray<ISymbol> ObjectIds { get; } = Host.Members("P:Rhino.DocObjects.RhinoObject.Id");

    internal ImmutableArray<ISymbol> AttributeEdits { get; } = [
        .. Host.Type("T:Rhino.DocObjects.ObjectAttributes")?.GetMembers().Where(static member =>
            member is IMethodSymbol { MethodKind: MethodKind.Ordinary, IsStatic: false } && s_writes.Any(write => member.Name.StartsWith(write, StringComparison.Ordinal))) ?? [],
    ];

    internal ImmutableArray<ISymbol> Commits { get; } = Host.Members(
        "O:Rhino.DocObjects.RhinoObject.CommitChanges", "O:Rhino.DocObjects.Tables.ObjectTable.ModifyAttributes", "O:Rhino.DocObjects.Tables.ObjectTable.Replace");

    internal ImmutableDictionary<ISymbol, ImmutableArray<ISymbol>> Erasures { get; } = Erasing(Host);

    // --- [COMMANDS]

    internal ImmutableArray<ISymbol> RunCommand { get; } = Host.Members("M:Rhino.Commands.Command.RunCommand(Rhino.RhinoDoc,Rhino.Commands.RunMode)");

    internal IFieldSymbol? ScriptRunner { get; } = Host.Members("F:Rhino.Commands.Style.ScriptRunner").OfType<IFieldSymbol>().FirstOrDefault();

    internal ImmutableArray<ISymbol> Scripts { get; } = Host.Members("O:Rhino.RhinoApp.RunScript");

    internal ImmutableArray<ISymbol> MenuScripts { get; } = Host.Members("O:Rhino.RhinoApp.RunMenuScript");

    internal ImmutableDictionary<string, ImmutableArray<ISymbol>> ScriptedCommands { get; } = Scripted(Host);

    internal ImmutableArray<ISymbol> Deletions { get; } = Host.Members("E:Rhino.RhinoDoc.DeleteRhinoObject");

    internal ImmutableArray<ISymbol> Inputs { get; } = Host.Members(
        "O:Rhino.UI.UserInterfaceObjectBase.OnMouseDown", "O:Rhino.UI.UserInterfaceObjectBase.OnMouseUp", "O:Rhino.UI.UserInterfaceObjectBase.OnMouseMove",
        "O:Rhino.UI.UserInterfaceObjectBase.OnMouseClick", "O:Rhino.UI.UserInterfaceObjectBase.OnMouseDoubleClick", "O:Rhino.UI.RotationGripUserInterfaceObject.OnRotationDrag",
        "O:Rhino.UI.GripUserInterfaceObject.OnDrag", "O:Rhino.UI.UserInterfaceSlider.OnValueChanged", "O:Rhino.UI.UserInterfaceCheckBox.OnCheckedChanged",
        "O:Rhino.UI.UserInterfaceRadioButton.OnCheckedChanged", "O:Rhino.UI.UserInterfaceDropDown.OnSelectedIndexChanged", "O:Rhino.UI.UserInterfaceTextBox.OnTextChanged",
        "O:Rhino.UI.UserInterfaceTextBox.OnTextCommitted");

    internal ImmutableArray<ISymbol> InputEvents { get; } = Host.Members(
        "E:Rhino.UI.UserInterfaceButton.Click", "E:Rhino.UI.UserInterfaceSlider.ValueChanged", "E:Rhino.UI.UserInterfaceCheckBox.CheckedChanged",
        "E:Rhino.UI.UserInterfaceRadioButton.CheckedChanged", "E:Rhino.UI.UserInterfaceDropDown.SelectedIndexChanged", "E:Rhino.UI.UserInterfaceTextBox.TextChanged",
        "E:Rhino.UI.UserInterfaceTextBox.TextCommitted");

    internal ImmutableArray<ISymbol> RecordedInputs { get; } = Host.Members("O:Rhino.UI.UserInterfaceObjectBase.OnRunCommand");

    internal ImmutableArray<ISymbol> UndoRecords { get; } = Host.Members("O:Rhino.RhinoDoc.BeginUndoRecord");

    internal ImmutableArray<ISymbol> ObjectEdits { get; } = [
        .. Host.Type("T:Rhino.DocObjects.Tables.ObjectTable")?.GetMembers().Where(static member =>
            member is IMethodSymbol { MethodKind: MethodKind.Ordinary } && s_edits.Any(edit => member.Name.StartsWith(edit, StringComparison.Ordinal))) ?? [],
    ];

    // --- [THREADS]

    internal ImmutableArray<ISymbol> AppDispatchers { get; } = Host.Members("O:Rhino.RhinoApp.InvokeOnUiThread", "O:Rhino.RhinoApp.InvokeAndWait");

    internal ImmutableArray<ISymbol> Blocking { get; } = Host.Members("O:Rhino.RhinoApp.InvokeAndWait", "O:Eto.Forms.Application.Invoke");

    internal ImmutableArray<ISymbol> Posting { get; } = Host.Members("O:Eto.Forms.Application.InvokeAsync");

    internal ImmutableArray<ISymbol> Waits { get; } = Host.Members(
        "O:System.Threading.Tasks.Task.Wait", "P:System.Threading.Tasks.Task`1.Result", "O:System.Runtime.CompilerServices.TaskAwaiter.GetResult",
        "O:System.Runtime.CompilerServices.TaskAwaiter`1.GetResult");

    internal ImmutableArray<ISymbol> Awaiters { get; } = Host.Members("O:System.Threading.Tasks.Task.GetAwaiter", "O:System.Threading.Tasks.Task`1.GetAwaiter");

    internal ImmutableArray<ISymbol> Disposals { get; } = Host.Members("M:System.IDisposable.Dispose", "M:System.IAsyncDisposable.DisposeAsync");

    internal ImmutableArray<ISymbol> Dispatchers
        => field.IsDefault
            ? field = [.. AppDispatchers, .. Host.Members("O:Eto.Forms.Application.Invoke", "O:Eto.Forms.Application.InvokeAsync", "O:Eto.Forms.Application.AsyncInvoke")]
            : field;

    internal ImmutableArray<ISymbol> Backgrounds { get; } = [
        .. Host.Members(
            $"O:{typeof(Task).FullName}.{nameof(Task.Run)}",
            $"O:{typeof(TaskFactory).FullName}.{nameof(TaskFactory.StartNew)}",
            $"O:{typeof(TaskFactory<>).FullName}.{nameof(TaskFactory<>.StartNew)}",
            $"O:{typeof(ThreadPool).FullName}.{nameof(ThreadPool.QueueUserWorkItem)}",
            $"O:{typeof(ThreadPool).FullName}.{nameof(ThreadPool.UnsafeQueueUserWorkItem)}"),
        .. Host.Type(typeof(Thread))?.InstanceConstructors ?? [],
    ];

    internal ImmutableArray<ISymbol> ThreadBound { get; } = Host.Members(
        "M:Rhino.Runtime.InProcess.RhinoCore.Run", "M:Rhino.Runtime.InProcess.RhinoCore.RaiseIdle", "M:Rhino.Runtime.InProcess.RhinoCore.DoIdle",
        "M:Rhino.Runtime.InProcess.RhinoCore.DoEvents", "M:Rhino.Runtime.InProcess.RhinoCore.InvokeInHostContext(System.Action)", "M:Rhino.Runtime.Skin.OpenNewDocument(System.String)");

    internal ImmutableArray<ISymbol> Watchers { get; } = [.. Host.Type("T:Rhino.EventWatcher")?.GetMembers().OfType<IEventSymbol>() ?? []];

    internal ImmutableArray<ISymbol> InvokeRequired { get; } = Host.Members("P:Rhino.RhinoApp.InvokeRequired");

    internal ImmutableArray<ISymbol> IsOnMainThread { get; } = Host.Members("P:Rhino.RhinoApp.IsOnMainThread");

    internal ImmutableArray<ISymbol> RunningInside { get; } = Host.Members("P:Rhino.Runtime.HostUtils.RunningAsRhinoInside");

    internal ImmutableArray<ISymbol> PartlyUnattended { get; } = Host.Members("P:Rhino.RhinoApp.IsRunningHeadless", "P:Rhino.RhinoApp.IsRunningBatchMode");

    internal ImmutableArray<ISymbol> Unattended { get; } = Host.Members("P:Rhino.RhinoApp.IsRunningUnattended");

    internal ImmutableArray<ISymbol> Modals { get; } = [
        .. Host.Members(
            "O:Eto.Forms.Dialog.ShowModal", "O:Eto.Forms.Dialog.ShowModalAsync", "O:Eto.Forms.Dialog`1.ShowModal", "O:Eto.Forms.Dialog`1.ShowModalAsync",
            "O:Eto.Forms.CommonDialog.ShowDialog", "O:Eto.Forms.MessageBox.Show",
            "O:Grasshopper2.UI.ErrorFeedback.Error.ShowModal", "O:Rhino.Runtime.Notifications.Notification.ShowModal"),
        .. Host.Type("T:Rhino.UI.Dialogs")?.GetMembers().Where(static member =>
            member is IMethodSymbol { MethodKind: MethodKind.Ordinary } && member.Name.StartsWith("Show", StringComparison.Ordinal)) ?? [],
    ];

    internal ImmutableArray<ISymbol> SharedInstances { get; } = Shared(Host);

    // --- [HOSTS]

    internal ImmutableArray<ISymbol> MacTests { get; } = Host.Members(
        "M:System.OperatingSystem.IsMacOS", "P:Rhino.Runtime.HostUtils.RunningOnOSX", "P:Eto.Platform.IsMac", "P:Eto.OperatingSystemPlatform.IsMac");

    internal ImmutableArray<ISymbol> OtherTests { get; } = [
        .. Host.Type(typeof(OperatingSystem))?.GetMembers()
            .Where(static member => member is IMethodSymbol { IsStatic: true, Parameters.IsEmpty: true, ReturnType.SpecialType: SpecialType.System_Boolean })
            .Except(Host.Members("M:System.OperatingSystem.IsMacOS"), SymbolEqualityComparer.Default) ?? [],
        .. Host.Members(
            "P:Rhino.Runtime.HostUtils.RunningOnWindows", "P:Rhino.Runtime.HostUtils.RunningOnLinux", "P:Rhino.Runtime.HostUtils.RunningOniOS",
            "P:Eto.Platform.IsWpf", "P:Eto.Platform.IsWinForms", "P:Eto.OperatingSystemPlatform.IsWindows", "P:Eto.OperatingSystemPlatform.IsLinux"),
    ];

    internal INamedTypeSymbol? Supported { get; } = Host.Type("T:System.Runtime.Versioning.SupportedOSPlatformAttribute");

    internal INamedTypeSymbol? Unsupported { get; } = Host.Type("T:System.Runtime.Versioning.UnsupportedOSPlatformAttribute");

    internal ImmutableArray<ISymbol> AspectRestores { get; } = Host.Members("O:Rhino.DocObjects.Tables.NamedViewTable.RestoreWithAspectRatio");

    internal ImmutableArray<ISymbol> FloatingViews { get; } = Host.Members("P:Rhino.Display.RhinoView.Floating");

    internal ImmutableArray<ISymbol> DocumentOpens { get; } = Host.Members(
        "M:Rhino.RhinoDoc.Open(System.String,System.Boolean@)", "M:Rhino.RhinoDoc.OpenInteractive(System.String,System.Boolean@)");

    internal ImmutableArray<ISymbol> CommandLines { get; } = Host.Members("O:System.Environment.GetCommandLineArgs");

    internal ImmutableArray<ISymbol> PlugInLoads { get; } = Host.Members("M:Rhino.PlugIns.PlugIn.LoadPlugIn(System.String,System.Guid@)");

    internal ImmutableArray<ISymbol> PlugInSuccesses { get; } = Host.Members(
        "F:Rhino.PlugIns.LoadPlugInResult.Success", "F:Rhino.PlugIns.LoadPlugInResult.SuccessAlreadyLoaded");

    // --- [DISPLAY]

    internal ImmutableArray<ISymbol> ModeOverrides { get; } = Host.Members("O:Rhino.DocObjects.ObjectAttributes.SetDisplayModeOverride");

    internal ImmutableArray<ISymbol> CameraLocations { get; } = Host.Members(
        "O:Rhino.Display.RhinoViewport.SetCameraLocation", "O:Rhino.Display.RhinoViewport.SetCameraLocations", "O:Rhino.DocObjects.ViewportInfo.SetCameraLocation");

    internal ImmutableArray<ISymbol> TwoPointProjections { get; } = Host.Members(
        "O:Rhino.Display.RhinoViewport.ChangeToTwoPointPerspectiveProjection", "O:Rhino.DocObjects.ViewportInfo.ChangeToTwoPointPerspectiveProjection");

    internal ImmutableArray<ISymbol> MainViewport { get; } = Host.Members("P:Rhino.Display.RhinoView.MainViewport");

    internal ImmutableArray<ISymbol> PipelineAttributes { get; } = Host.Members("P:Rhino.Display.DisplayPipeline.DisplayPipelineAttributes");

    internal ImmutableDictionary<ISymbol, ImmutableArray<ISymbol>> Closes { get; } = Paired(Host);

    internal ImmutableArray<ISymbol> Streams { get; } = Host.Members("T:Rhino.FileIO.TextLog", "T:Rhino.FileIO.BinaryArchiveWriter", "T:Rhino.FileIO.BinaryArchiveReader");

    internal ImmutableDictionary<ISymbol, ImmutableArray<ISymbol>> Snapshots { get; } = Pairs(
        from write in Effects(Host)
        from read in write.ContainingType.GetMembers($"Get{write.Name[3..]}")
        select (write, read));

    // --- [GEOMETRY]

    internal ImmutableArray<ISymbol> Collapses { get; } = Host.Members("O:Rhino.Geometry.Mesh.CollapseFacesByEdgeLength");

    internal ImmutableArray<ISymbol> Unsets { get; } = [
        .. Host.Members("F:Rhino.RhinoMath.UnsetValue", "F:Rhino.RhinoMath.UnsetSingle", "F:Rhino.RhinoMath.UnsetIntIndex"),
        .. Host.Type("T:Rhino.Geometry.Point3d")?.ContainingNamespace.GetTypeMembers().Where(static type => type.TypeKind is TypeKind.Struct)
            .SelectMany(static type => type.GetMembers("Unset").Where(member => member.IsStatic && Same(type, Typed(member)))) ?? [],
    ];

    internal ImmutableArray<ISymbol> UnsetInputs { get; } = Host.Members(
        "P:Rhino.DocObjects.SectionStyle.HatchIndex", "P:Rhino.DocObjects.SectionStyle.BoundaryLinetypeIndex",
        "M:Rhino.UI.StatusBar.UpdateProgressMeter(System.UInt32,System.String,System.Int32,System.Boolean)");

    internal ImmutableArray<ISymbol> UnsetResults { get; } = Host.Members(
        "P:Rhino.Geometry.Interval.Min", "P:Rhino.Geometry.Interval.Max", "O:Rhino.Geometry.Interval.ParameterAt", "M:Rhino.Geometry.Interval.NormalizedParameterAt(System.Double)",
        "M:Rhino.Geometry.Vector3d.VectorAngle(Rhino.Geometry.Vector3d,Rhino.Geometry.Vector3d)",
        "M:Rhino.Geometry.Vector3d.VectorAngle(Rhino.Geometry.Vector3d,Rhino.Geometry.Vector3d,Rhino.Geometry.Plane)",
        "M:Rhino.Geometry.Arc.ClosestParameter(Rhino.Geometry.Point3d)", "P:Rhino.Geometry.Box.Area", "P:Rhino.Geometry.Box.Volume");

    internal ImmutableArray<ISymbol> Reductions { get; } = Host.Members("O:Rhino.Geometry.Mesh.Reduce");

    internal ImmutableArray<ISymbol> ReductionObservers { get; } = Host.Members(
        "P:Rhino.Geometry.ReduceMeshParameters.CancelToken", "P:Rhino.Geometry.ReduceMeshParameters.ProgressReporter");

    internal ImmutableArray<ISymbol> Sweeps { get; } = Host.Members(
        "O:Rhino.Geometry.SweepOneRail.PerformSweep", "O:Rhino.Geometry.SweepOneRail.PerformSweepRefit", "O:Rhino.Geometry.SweepOneRail.PerformSweepRebuild",
        "O:Rhino.Geometry.SweepTwoRail.PerformSweep", "O:Rhino.Geometry.SweepTwoRail.PerformSweepRefit", "O:Rhino.Geometry.SweepTwoRail.PerformSweepRebuild");

    internal ImmutableArray<ISymbol> SweepTolerances { get; } = Host.Members(
        "P:Rhino.Geometry.SweepOneRail.SweepTolerance", "P:Rhino.Geometry.SweepOneRail.AngleToleranceRadians",
        "P:Rhino.Geometry.SweepTwoRail.SweepTolerance", "P:Rhino.Geometry.SweepTwoRail.AngleToleranceRadians");

    internal ImmutableArray<ISymbol> LegacySweeper { get; } = Host.Members("P:Rhino.Geometry.SweepTwoRail.UseLegacySweeper");

    internal ImmutableArray<ISymbol> RailSweeps => field.IsDefault ? field = [.. Sweeps.Where(sweep => LegacySweeper.Any(legacy => Same(legacy.ContainingType, sweep.ContainingType)))] : field;

    internal ImmutableArray<(ImmutableArray<ISymbol> Outputs, ImmutableArray<ISymbol> Requests)> Requested { get; } = [
        (Host.Members("P:Rhino.Geometry.MeshSplitOptions.OpenCutEnds"), Host.Members("P:Rhino.Geometry.MeshSplitOptions.RequestOpenCutEnds")),
        (Host.Members("P:Rhino.Geometry.MeshBooleanOptions.UnmergedResultPairs", "P:Rhino.Geometry.MeshBooleanOptions.OpenResults", "P:Rhino.Geometry.MeshBooleanOptions.FailedInputPairs"),
            Host.Members("P:Rhino.Geometry.MeshBooleanOptions.RequestReport")),
    ];

    internal ImmutableArray<ISymbol> GeometryEdits
        => field.IsDefault
            ? field = Host.Members([
                .. from row in s_shaping
                   from edit in row.Edits
                   select $"O:Rhino.Geometry.{row.Owner}.{edit}",
                "M:Rhino.Geometry.Surface.Extend(System.Int32,Rhino.Geometry.Interval)",
            ])
            : field;

    internal ImmutableHashSet<ISymbol> NullResults => field ??= Documented(Host);

    internal ImmutableArray<ISymbol> EmptyResults { get; } = Host.Members("O:Rhino.Geometry.Curve.JoinCurves");

    internal ImmutableArray<ISymbol> MissingIndexes { get; } = Host.Members(
        "O:Grasshopper2.Geometry.SpatialTree.SpatialTree`1.NearestItem", "O:Grasshopper2.Geometry.SpatialTree.SpatialTree`1.FurthestItem");

    // --- [SETTINGS]

    internal ImmutableDictionary<ISymbol, ImmutableArray<ISymbol>> Attempts { get; } = Attempted(Host);

    internal ImmutableArray<ISymbol> Keys { get; } = Host.Members("P:Rhino.PersistentSettings.Keys", "P:Rhino.Collections.ArchivableDictionary.Keys");

    internal ImmutableHashSet<ISymbol> KeyTests => field ??= [
        with(SymbolEqualityComparer.Default),
        .. Host.Members("M:Rhino.PersistentSettings.ContainsKey(System.String)", "M:Rhino.Collections.ArchivableDictionary.ContainsKey(System.String)"),
        .. Attempts.Values.SelectMany(static attempts => attempts),
    ];

    internal ImmutableDictionary<ISymbol, ImmutableArray<ISymbol>> Pointers { get; } = Pairs(
        from accessor in Host.Type("T:Rhino.Runtime.Interop")?.GetMembers().OfType<IMethodSymbol>() ?? []
        where accessor is { IsStatic: true, ReturnType.SpecialType: SpecialType.System_IntPtr, Parameters.IsEmpty: false }
        select ((ISymbol)accessor.Parameters[0].Type.OriginalDefinition, (ISymbol)accessor));

    internal ImmutableArray<ISymbol> NamedSelections { get; } = Host.Members("P:Rhino.RhinoDoc.NamedSelections");

    // --- [OPERATIONS]

    internal bool EtoMember(ISymbol member) => Widget is { } widget && !member.IsStatic && Derives(member.ContainingType, widget);

    internal bool Bound(ISymbol member) => EtoMember(member) || Among(member, ThreadBound);

    internal bool InterfaceType(ITypeSymbol? type)
        => type?.ContainingNamespace is { } space && Containers(Host.Compilation.GetCompilationNamespace(space)).Any(held => Same(held, _interface));

    internal static bool TableIndex(IParameterSymbol parameter)
        => parameter.Type.SpecialType is SpecialType.System_Int32 && parameter.Name.EndsWith("index", StringComparison.OrdinalIgnoreCase)
        && !parameter.Name.StartsWith("start", StringComparison.OrdinalIgnoreCase);

    internal bool Tolerance(IParameterSymbol parameter)
        => parameter.Type.SpecialType is SpecialType.System_Double && parameter.Name.IndexOf("tol", StringComparison.OrdinalIgnoreCase) >= 0
        && (Same(parameter.ContainingAssembly, Document?.ContainingAssembly) || Same(parameter.ContainingAssembly, _component?.ContainingAssembly));

    private static ImmutableDictionary<ISymbol, ImmutableArray<ISymbol>> Pairs(IEnumerable<(ISymbol Key, ISymbol Value)> rows)
        => rows.GroupBy(static row => row.Key, static row => row.Value, SymbolEqualityComparer.Default)
            .ToImmutableDictionary(static row => row.Key, static row => row.ToImmutableArray(), SymbolEqualityComparer.Default);

    private static bool SameSignature(IEnumerable<IParameterSymbol> first, IEnumerable<IParameterSymbol> second)
        => first.Select(static parameter => parameter.Type).SequenceEqual(second.Select(static parameter => parameter.Type), SymbolEqualityComparer.Default);

    private static ImmutableDictionary<ISymbol, ImmutableArray<ISymbol>> Addressed(Host host)
        => Pairs(
            from active in host.Members(
                "O:Rhino.RhinoApp.RunScript", "O:Rhino.RhinoApp.SetFocusToMainWindow",
                "O:Rhino.UI.StatusBar.ShowProgressMeter", "O:Rhino.UI.StatusBar.UpdateProgressMeter", "O:Rhino.UI.StatusBar.HideProgressMeter",
                "O:Rhino.UI.Panels.ClosePanel", "O:Rhino.UI.DrawingUtilities.CreateMeshPreviewImage",
                "O:Rhino.Input.RhinoGet.GetPointOnMesh", "O:Rhino.Render.RenderContentType.NewContentFromTypeId").OfType<IMethodSymbol>()
            from stated in active.ContainingType.GetMembers(active.Name).OfType<IMethodSymbol>()
            where stated.Parameters.Length == active.Parameters.Length + 1 && stated.Parameters.Any(document =>
                (document.Type.SpecialType is SpecialType.System_UInt32 || Same(document.Type, host.Type("T:Rhino.RhinoDoc")))
                && SameSignature(stated.Parameters.Where(parameter => parameter.Ordinal != document.Ordinal), active.Parameters))
            select ((ISymbol)active, (ISymbol)stated));

    private static ImmutableDictionary<ISymbol, ImmutableArray<ISymbol>> Tabled(Host host)
        => Pairs(
            from row in new[] {
                (Component: "T:Rhino.DocObjects.Layer", Table: "P:Rhino.RhinoDoc.Layers"),
                (Component: "T:Rhino.DocObjects.Material", Table: "P:Rhino.RhinoDoc.Materials"),
                (Component: "T:Rhino.DocObjects.Linetype", Table: "P:Rhino.RhinoDoc.Linetypes"),
                (Component: "T:Rhino.DocObjects.DimensionStyle", Table: "P:Rhino.RhinoDoc.DimStyles"),
                (Component: "T:Rhino.DocObjects.InstanceDefinition", Table: "P:Rhino.RhinoDoc.InstanceDefinitions"),
            }
            from component in host.Members(row.Component)
            from table in host.Members(row.Table)
            select (component, table));

    private static ImmutableDictionary<ISymbol, ImmutableArray<ISymbol>> Erasing(Host host)
        => Pairs(
            from table in host.Members("T:Rhino.DocObjects.Tables.StringTable", "T:Rhino.FileIO.File3dmStringTable").OfType<INamedTypeSymbol>()
            from write in table.GetMembers("SetString").OfType<IMethodSymbol>()
            where write.Parameters.All(static parameter => parameter.Type.SpecialType is SpecialType.System_String)
            from delete in table.GetMembers("Delete").OfType<IMethodSymbol>()
            where delete.Parameters.Length == write.Parameters.Length - 1 && SameSignature(delete.Parameters, write.Parameters.Take(delete.Parameters.Length))
            select ((ISymbol)write, (ISymbol)delete));

    private static ImmutableDictionary<string, ImmutableArray<ISymbol>> Scripted(Host host)
        => new[] {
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
            (Command: "Render", Members: host.Members("M:Rhino.Render.RenderPipeline.Render")),
            (Command: "CloseRenderWindow", Members: host.Members("M:Rhino.Render.RenderPipeline.CloseWindow")),
        }.ToImmutableDictionary(static row => row.Command, static row => row.Members, StringComparer.OrdinalIgnoreCase);

    private static ImmutableArray<ISymbol> Shared(Host host)
        => [
            .. from owner in host.Members(
                   "T:Eto.Drawing.SystemFonts", "T:Eto.Drawing.Fonts", "T:Eto.Drawing.Brushes", "T:Eto.Drawing.Pens", "T:Eto.Drawing.SystemIcons", "T:Eto.Forms.Cursors")
                   .OfType<INamedTypeSymbol>()
               from member in owner.GetMembers()
               where (member switch {
                   IMethodSymbol { MethodKind: MethodKind.Ordinary } method => method.ReturnType,
                   IPropertySymbol property => property.Type,
                   _ => null,
               })?.AllInterfaces.Any(static face => face.SpecialType is SpecialType.System_IDisposable) is true
               select member,
            .. host.Members(
                "O:Grasshopper2.Eto.Drawing.StandardFonts.Sans", "O:Grasshopper2.Eto.Drawing.StandardFonts.Mono", "P:Grasshopper2.Extensions.BrushExtensionMethods.ChequerTexture"),
        ];

    private static ImmutableArray<ISymbol> Effects(Host host) => host.Members(
        "O:Rhino.Display.DisplayPipelineAttributes.SetColorFadeEffect", "O:Rhino.Display.DisplayPipelineAttributes.SetDitherTransparencyEffect",
        "O:Rhino.Display.DisplayPipelineAttributes.SetDiagonalHatchEffect");

    private static ImmutableDictionary<ISymbol, ImmutableArray<ISymbol>> Paired(Host host)
        => Pairs([
            .. Closing(
                host.Members("T:Rhino.Display.DisplayPipeline", "T:Rhino.Runtime.ViewCaptureWriter", "T:Rhino.FileIO.TextLog").OfType<INamedTypeSymbol>()
                    .SelectMany(static owner => owner.GetMembers()).Where(static member => member.Name.StartsWith("Push", StringComparison.Ordinal)), "Pop"),
            .. Closing(
                host.Members(
                    "O:Rhino.Render.RenderContent.BeginChange", "O:Rhino.Render.PostEffects.PostEffect.BeginChange", "O:Rhino.Render.RenderMaterialTable.BeginChange",
                    "O:Rhino.Render.RenderEnvironmentTable.BeginChange", "O:Rhino.Render.RenderTextureTable.BeginChange", "O:Rhino.RhinoDoc.BeginUndoRecord",
                    "O:Rhino.FileIO.BinaryArchiveWriter.BeginWrite3dmChunk", "O:Rhino.FileIO.BinaryArchiveReader.BeginRead3dmChunk"), "End"),
            .. Effects(host).Concat(host.Members(
                "P:Rhino.DocObjects.Tables.ViewTable.RedrawEnabled", "P:Rhino.RhinoDoc.UndoRecordingEnabled", "P:Grasshopper2.Doc.SolutionServer.EnableSolutions"))
                .Select(static member => (member, member)),
        ]);

    private static IEnumerable<(ISymbol Open, ISymbol Close)> Closing(IEnumerable<ISymbol> opens, string verb)
        => from open in opens
           from close in open.ContainingType.GetMembers()
           where close.Name.StartsWith(verb, StringComparison.Ordinal) && open.Name.EndsWith(close.Name[verb.Length..], StringComparison.Ordinal)
           select (open, close);

    private static ImmutableHashSet<ISymbol> Documented(Host host) {
        using StreamReader ids = new(typeof(RhinoSdk).Assembly.GetManifestResourceStream("NullResults.txt"));
        return [with(SymbolEqualityComparer.Default), .. host.Members([.. ids.ReadToEnd().Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries)])];
    }

    private static ImmutableDictionary<ISymbol, ImmutableArray<ISymbol>> Attempted(Host host)
        => Pairs(
            from owner in host.Members("T:Rhino.PersistentSettings", "T:Rhino.Collections.ArchivableDictionary").OfType<INamedTypeSymbol>()
            from getter in owner.GetMembers().OfType<IMethodSymbol>()
            let indexed = getter.AssociatedSymbol is IPropertySymbol { IsIndexer: true }
            where indexed || (getter.MethodKind is MethodKind.Ordinary && getter.Name.StartsWith("Get", StringComparison.Ordinal))
            from attempt in owner.GetMembers(indexed ? "TryGetValue" : $"Try{getter.Name}").OfType<IMethodSymbol>()
            where attempt.Arity == getter.Arity
                && (attempt.Arity is 0 ? attempt : attempt.Construct([.. getter.TypeParameters])).Parameters is [.. var inputs, { RefKind: RefKind.Out, Type: var result }]
                && SymbolEqualityComparer.Default.Equals(result, getter.ReturnType) && SameSignature(inputs, getter.Parameters)
            select (Member(getter), (ISymbol)attempt));
}

internal sealed record GrasshopperSdk(Host Host) {
    private static readonly ImmutableArray<(string Access, string Read, ImmutableArray<string> Others)> s_accesses = [
        ("F:Grasshopper2.Parameters.Access.Item", "M:Grasshopper2.Components.IDataAccess.GetItem``1(System.Int32,``0@)", [
            "O:Grasshopper2.Components.IDataAccess.GetNull", "O:Grasshopper2.Components.IDataAccess.GetMeta",
            "O:Grasshopper2.Components.IDataAccess.GetPear", "O:Grasshopper2.Components.IDataAccess.GetIPear",
        ]),
        ("F:Grasshopper2.Parameters.Access.Twig", "M:Grasshopper2.Components.IDataAccess.GetTwig``1(System.Int32,Grasshopper2.Data.Twig{``0}@)", [
            "O:Grasshopper2.Components.IDataAccess.GetItemArray", "O:Grasshopper2.Components.IDataAccess.GetNullArray",
            "O:Grasshopper2.Components.IDataAccess.GetMetaArray", "O:Grasshopper2.Components.IDataAccess.GetITwig",
        ]),
        ("F:Grasshopper2.Parameters.Access.Tree", "M:Grasshopper2.Components.IDataAccess.GetTree``1(System.Int32,Grasshopper2.Data.Tree{``0}@)", [
            "O:Grasshopper2.Components.IDataAccess.GetITree",
        ]),
    ];

    internal INamedTypeSymbol? Component { get; } = Host.Type("T:Grasshopper2.Components.Component");

    internal INamedTypeSymbol? DataAccess { get; } = Host.Type("T:Grasshopper2.Components.IDataAccess");

    internal INamedTypeSymbol? DocumentObject { get; } = Host.Type("T:Grasshopper2.Doc.IDocumentObject");

    internal INamedTypeSymbol? Reader { get; } = Host.Type("T:GrasshopperIO.IReader");

    internal ImmutableArray<ISymbol> Stores { get; } = Host.Members("M:Grasshopper2.Doc.DocumentObject.Store(GrasshopperIO.IWriter)");

    // --- [THREADS]

    internal ImmutableArray<ISymbol> Processes { get; } = Host.Members("O:Grasshopper2.Components.Component.Process");

    internal ImmutableArray<ISymbol> Hooks { get; } = Host.Members("O:Grasshopper2.Components.Component.BeforeProcess", "O:Grasshopper2.Components.Component.PreProcess");

    internal ImmutableArray<ISymbol> Threading { get; } = Host.Members("P:Grasshopper2.Components.Component.Threading");

    internal IFieldSymbol? InterfaceThread { get; } = Host.Members("F:Grasshopper2.Components.ThreadingState.UiSingleThreaded").OfType<IFieldSymbol>().FirstOrDefault();

    internal ImmutableArray<ISymbol> AnimationProgress { get; } = Host.Members("E:Grasshopper2.Animation.AnimationServer.Progress");

    internal ImmutableArray<ISymbol> Waits { get; } = Host.Members("O:Grasshopper2.Doc.SolutionServer.StartWait");

    internal ImmutableArray<ISymbol> Parallels { get; } = Host.Members(
        $"O:{typeof(Parallel).FullName}.{nameof(Parallel.For)}",
        $"O:{typeof(Parallel).FullName}.{nameof(Parallel.ForEach)}",
        $"O:{typeof(Parallel).FullName}.{nameof(Parallel.Invoke)}",
        $"O:{typeof(ParallelEnumerable).FullName}.{nameof(ParallelEnumerable.AsParallel)}");

    internal ImmutableArray<ISymbol> Budgets { get; } = Host.Members("O:Grasshopper2.Parallel.ParallelBudget.For");

    internal ImmutableArray<ISymbol> Tokens { get; } = Host.Members("P:Grasshopper2.Doc.Solution.Token");

    // --- [DECLARATIONS]

    internal INamedTypeSymbol? Merit { get; } = Host.Type("T:Grasshopper2.Types.Conversion.MeritAttribute");

    internal ImmutableArray<IFieldSymbol> Zilch { get; } = [.. Host.Members("F:Grasshopper2.Types.Conversion.Merit.Zilch").OfType<IFieldSymbol>()];

    internal ImmutableArray<INamedTypeSymbol> Harvested { get; } = [
        .. Host.Members(
            "T:Grasshopper2.Types.Conversion.ConversionRepository", "T:Grasshopper2.Types.Assistant.TypeAssistant`1",
            "T:Grasshopper2.Types.Assistant.CurveAssistant`1", "T:Grasshopper2.Types.Assistant.SurfaceAssistant`1").OfType<INamedTypeSymbol>(),
    ];

    internal ImmutableArray<(INamedTypeSymbol Face, INamedTypeSymbol Base)> Assistants { get; } = [
        .. from row in new[] {
               (Face: "T:Grasshopper2.Types.Assistant.ITypeAssistant", Base: "T:Grasshopper2.Types.Assistant.TypeAssistant`1"),
               (Face: "T:Grasshopper2.Types.Assistant.ICurveAssistant", Base: "T:Grasshopper2.Types.Assistant.CurveAssistant`1"),
               (Face: "T:Grasshopper2.Types.Assistant.ISurfaceAssistant", Base: "T:Grasshopper2.Types.Assistant.SurfaceAssistant`1"),
           }
           from face in Host.Members(row.Face).OfType<INamedTypeSymbol>()
           from root in Host.Members(row.Base).OfType<INamedTypeSymbol>()
           select (face, root),
    ];

    internal ImmutableArray<(ImmutableArray<ISymbol> One, ImmutableArray<ISymbol> Other)> RoundTrips { get; } = [
        (Host.Members("O:Grasshopper2.Types.Assistant.TypeAssistant`1.Format"), Host.Members("O:Grasshopper2.Types.Assistant.TypeAssistant`1.Parse")),
        (Host.Members("O:Grasshopper2.Types.Assistant.TypeAssistant`1.Write"), Host.Members("O:Grasshopper2.Types.Assistant.TypeAssistant`1.Read")),
    ];

    internal ImmutableArray<ISymbol> Registrations { get; } = Host.Members(
        "M:Grasshopper2.Types.Conversion.ConversionServer.TryAddConversion(System.Reflection.MethodInfo)", "O:Grasshopper2.Types.Assistant.TypeAssistantServer.Register");

    internal ImmutableArray<ISymbol> Errors { get; } = Host.Members("O:Grasshopper2.Types.Conversion.ConversionRepository.CustomError");

    internal INamedTypeSymbol? Setting { get; } = Host.Type("T:Grasshopper2.Settings.Setting`1");

    internal ImmutableArray<ITypeSymbol> Settled { get; } = [
        .. new[] { SpecialType.System_String, SpecialType.System_Boolean, SpecialType.System_Int32, SpecialType.System_Single, SpecialType.System_Double, SpecialType.System_DateTime }
            .Select(Host.Compilation.GetSpecialType),
        .. Host.Members("T:System.Guid", "T:System.TimeSpan", "T:Eto.Drawing.Color", "T:Eto.Drawing.SizeF", "T:Eto.Drawing.PointF", "T:Eto.Drawing.RectangleF").OfType<ITypeSymbol>(),
    ];

    internal INamedTypeSymbol? Storable { get; } = Host.Type("T:GrasshopperIO.IStorable");

    internal ImmutableArray<ISymbol> SandBox { get; } = Host.Members("F:Grasshopper2.Settings.SandBoxChanged");

    internal ImmutableArray<ISymbol> Adders { get; } = Host.Members(
        "O:Grasshopper2.Components.InputAdder.Add", "O:Grasshopper2.Components.OutputAdder.Add", "O:Grasshopper2.Components.ModularInputAdder.Add",
        "O:Grasshopper2.Components.ModularInputAdder.AddHidden", "O:Grasshopper2.Components.ModularOutputAdder.Add", "O:Grasshopper2.Components.ComponentParameters.AddInput",
        "O:Grasshopper2.Components.ComponentParameters.AddOutput");

    internal INamedTypeSymbol? Parameter { get; } = Host.Type("T:Grasshopper2.Parameters.IParameter");

    internal INamedTypeSymbol? Undo { get; } = Host.Type("T:Grasshopper2.Undo.ActionList");

    internal ImmutableArray<ISymbol> Named
        => field.IsDefault
            ? field = [
                .. from type in Host.Type("T:Grasshopper2.Parameters.AbstractParameter") is { ContainingAssembly.GlobalNamespace: var space } root ? CallGraph.Types(space).Where(held => Derives(held, root)) : []
                   from made in type.InstanceConstructors
                   where made.DeclaredAccessibility is Accessibility.Public or Accessibility.Protected
                       && made.Parameters is [{ Type.SpecialType: SpecialType.System_String }, { Type.SpecialType: SpecialType.System_String }, { Type.SpecialType: SpecialType.System_String }, ..]
                   select made,
            ]
            : field;

    internal ImmutableArray<ISymbol> Undoable
        => field.IsDefault
            ? field = [
                .. from type in Undo is { ContainingAssembly.GlobalNamespace: var space } ? CallGraph.Types(space) : []
                   where type.DeclaredAccessibility is Accessibility.Public
                   from method in type.GetMembers().OfType<IMethodSymbol>()
                   where method.DeclaredAccessibility is Accessibility.Public && method.Parameters.Any(parameter => parameter.HasExplicitDefaultValue && Same(parameter.Type, Undo))
                   select method,
            ]
            : field;

    // --- [DATA]

    internal ImmutableArray<ISymbol> InputDeclarations { get; } = Host.Members("O:Grasshopper2.Components.Component.AddInputs");

    internal INamedTypeSymbol? InputAdder { get; } = Host.Type("T:Grasshopper2.Components.InputAdder");

    internal ImmutableArray<ISymbol> UnitScales { get; } = Host.Members("O:Grasshopper2.Components.IDataAccess.GetUnitScaling");

    internal ImmutableDictionary<ISymbol, ISymbol> Reads { get; } = (
        from row in s_accesses
        from access in Host.Members(row.Access)
        from member in Host.Members([row.Read, .. row.Others])
        select (Member: member, Access: access)).ToImmutableDictionary(static row => row.Member, static row => row.Access, SymbolEqualityComparer.Default);

    internal ImmutableDictionary<ISymbol, ISymbol> Fits { get; } = (
        from row in s_accesses
        from access in Host.Members(row.Access)
        from read in Host.Members(row.Read)
        select (Access: access, Read: read)).ToImmutableDictionary(static row => row.Access, static row => row.Read, SymbolEqualityComparer.Default);

    internal ImmutableArray<ISymbol> TreeEdits { get; } = Edited([
        .. Host.Members(
            "T:Grasshopper2.Data.Tree`1", "T:Grasshopper2.Data.ITree", "T:Grasshopper2.Data.Twig`1", "T:Grasshopper2.Data.ITwig",
            "T:Grasshopper2.Data.Path", "T:Grasshopper2.Data.Paths", "T:Grasshopper2.Data.Modifiers", "T:Grasshopper2.Data.Meta.MetaData").OfType<INamedTypeSymbol>(),
    ]);

    // --- [OPERATIONS]

    private static ImmutableArray<ISymbol> Edited(ImmutableArray<INamedTypeSymbol> owners)
        => [
            .. from owner in owners
               from method in owner.GetMembers().OfType<IMethodSymbol>()
               where method is { MethodKind: MethodKind.Ordinary, IsStatic: false }
                   && owners.Any(made => Same(made, method.ReturnType) && (Same(made, owner) || owner.AllInterfaces.Any(face => Same(face, made))))
               select method,
        ];
}

internal sealed record EffectSdk(Host Host) {
    internal INamedTypeSymbol? Fin { get; } = Host.Type("T:LanguageExt.Fin`1");

    internal ImmutableArray<ISymbol> Lifts { get; } = Host.Members("O:LanguageExt.IO.lift", "O:LanguageExt.IO.pure");

    internal ImmutableArray<ISymbol> Sequences { get; } = [
        .. Host.Members("O:LanguageExt.IOExtensions.op_RightShift").OfType<IMethodSymbol>()
            .Where(method => method.Parameters is [_, { Type: var next }] && !Same(next, Host.Type("T:LanguageExt.Lower"))),
    ];

    internal ImmutableArray<ISymbol> Uses { get; } = Host.Members("O:LanguageExt.Prelude.use");

    internal ImmutableArray<ISymbol> Releases { get; } = [
        .. Host.Members(
            "O:LanguageExt.Traits.Final`1.Finally", "O:LanguageExt.Traits.FinalExtensions.Finally"),
        .. Host.Releases,
    ];
}
