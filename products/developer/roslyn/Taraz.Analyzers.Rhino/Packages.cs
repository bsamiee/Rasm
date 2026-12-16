using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class RhinoSdk(Host host) {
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
    private readonly INamespaceSymbol? _interface = host.Type("T:Rhino.UI.Dialogs") is { ContainingNamespace: var space } ? host.Compilation.GetCompilationNamespace(space) : null;

    // --- [TYPES]

    internal INamedTypeSymbol? Document { get; } = host.Type("T:Rhino.RhinoDoc");

    internal INamedTypeSymbol? App { get; } = host.Type("T:Rhino.RhinoApp");

    internal INamedTypeSymbol? PlugIn { get; } = host.Type("T:Rhino.PlugIns.PlugIn");

    internal INamedTypeSymbol? Command { get; } = host.Type("T:Rhino.Commands.Command");

    internal INamedTypeSymbol? CommandStyle { get; } = host.Type("T:Rhino.Commands.CommandStyleAttribute");

    internal INamedTypeSymbol? RhinoObject { get; } = host.Type("T:Rhino.DocObjects.RhinoObject");

    internal INamedTypeSymbol? Geometry { get; } = host.Type("T:Rhino.Geometry.GeometryBase");

    internal INamedTypeSymbol? Conduit { get; } = host.Type("T:Rhino.Display.DisplayConduit");

    internal INamedTypeSymbol? Panel { get; } = host.Type("T:Rhino.UI.IPanel");

    internal INamedTypeSymbol? Control { get; } = host.Type("T:Eto.Forms.Control");

    internal INamedTypeSymbol? Widget { get; } = host.Type("T:Eto.Widget");

    internal ImmutableArray<INamedTypeSymbol> Draws { get; } = [
        .. host.Members("T:Rhino.Display.DrawEventArgs", "T:Rhino.Input.Custom.GetPointDrawEventArgs").OfType<INamedTypeSymbol>(),
    ];

    // --- [DOCUMENTS]

    internal ImmutableArray<ISymbol> ActiveDocument { get; } = host.Members("P:Rhino.RhinoDoc.ActiveDoc");

    internal ISymbol? ReferenceComparison { get; } = host.Members("M:System.Object.ReferenceEquals(System.Object,System.Object)").FirstOrDefault();

    internal ImmutableArray<ISymbol> MainWindow { get; } = host.Members("P:Rhino.UI.RhinoEtoApp.MainWindow");

    internal ImmutableArray<ISymbol> DocumentWindow { get; } = host.Members("O:Rhino.UI.RhinoEtoApp.MainWindowForDocument");

    internal ImmutableArray<ISymbol> Serials { get; } = host.Members("P:Rhino.RhinoDoc.RuntimeSerialNumber");

    internal ImmutableDictionary<ISymbol, ImmutableArray<ISymbol>> DocumentOverloads { get; } = Pairs(
        from active in host.Members(
            "O:Rhino.RhinoApp.RunScript", "O:Rhino.RhinoApp.SetFocusToMainWindow",
            "O:Rhino.UI.StatusBar.ShowProgressMeter", "O:Rhino.UI.StatusBar.UpdateProgressMeter", "O:Rhino.UI.StatusBar.HideProgressMeter",
            "O:Rhino.UI.Panels.ClosePanel", "O:Rhino.UI.DrawingUtilities.CreateMeshPreviewImage",
            "O:Rhino.Input.RhinoGet.GetPointOnMesh", "O:Rhino.Render.RenderContentType.NewContentFromTypeId").OfType<IMethodSymbol>()
        from stated in active.ContainingType.GetMembers(active.Name).OfType<IMethodSymbol>()
        where stated.Parameters.Length == active.Parameters.Length + 1 && stated.Parameters.Any(document =>
            (document.Type.SpecialType is SpecialType.System_UInt32 || Same(document.Type, host.Type("T:Rhino.RhinoDoc")))
            && stated.Arity == active.Arity && stated.IsStatic == active.IsStatic
            && SymbolEqualityComparer.Default.Equals(stated.ReturnType, active.ReturnType)
            && stated.Parameters.Where(parameter => parameter.Ordinal != document.Ordinal)
                .Zip(active.Parameters, static (given, required) => given.RefKind == required.RefKind && SymbolEqualityComparer.Default.Equals(given.Type, required.Type))
                .All(static matches => matches))
        select ((ISymbol)active, (ISymbol)stated));

    internal ImmutableArray<ISymbol> Headless { get; } = host.Members("O:Rhino.RhinoDoc.CreateHeadless", "O:Rhino.RhinoDoc.OpenHeadless");

    internal ImmutableArray<ISymbol> Objects { get; } = host.Members("P:Rhino.RhinoDoc.Objects");

    internal ImmutableDictionary<ISymbol, ImmutableArray<ISymbol>> Tables { get; } = Pairs(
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

    internal ImmutableArray<ISymbol> Indexes { get; } = host.Members("P:Rhino.DocObjects.ModelComponent.Index", "P:Rhino.DocObjects.InstanceDefinition.Index");

    internal ImmutableArray<ISymbol> AttributeIndexes { get; } = host.Members(
        "P:Rhino.DocObjects.ObjectAttributes.LayerIndex", "P:Rhino.DocObjects.ObjectAttributes.LinetypeIndex", "P:Rhino.DocObjects.ObjectAttributes.MaterialIndex");

    internal ImmutableArray<ISymbol> TableProperties => field.IsDefault ? field = [.. Tables.Values.SelectMany(static held => held), .. Objects] : field;

    private ImmutableHashSet<ISymbol> IndexParameters
        => field ??= [
            with(SymbolEqualityComparer.Default),
            .. from table in TableProperties.OfType<IPropertySymbol>()
               from type in Bases(table.Type)
               from member in type.GetMembers()
               from parameter in member switch {
                   IMethodSymbol { MethodKind: MethodKind.Ordinary, IsStatic: false } method => method.Parameters,
                   IPropertySymbol { IsIndexer: true } indexer => indexer.Parameters,
                   _ => [],
               }
               where parameter.Type.SpecialType is SpecialType.System_Int32 && parameter.Name.EndsWith("index", StringComparison.OrdinalIgnoreCase)
                   && !parameter.Name.StartsWith("start", StringComparison.OrdinalIgnoreCase)
               select parameter.OriginalDefinition,
        ];

    internal ImmutableArray<ISymbol> IndexSinks
        => field.IsDefault
            ? field = [.. IndexParameters.Select(static parameter => parameter.ContainingSymbol).Concat(AttributeIndexes).Distinct(SymbolEqualityComparer.Default)]
            : field;

    internal ImmutableArray<ISymbol> ObjectStates { get; } = host.Members("P:Rhino.DocObjects.RhinoObject.Attributes", "P:Rhino.DocObjects.RhinoObject.Geometry");

    internal ImmutableArray<ISymbol> ObjectGivers { get; } = host.Members(
        "M:Rhino.DocObjects.ObjRef.Object", "M:Rhino.DocObjects.RhinoObject.FromRuntimeSerialNumber(System.UInt32)");

    internal ImmutableArray<ISymbol> ObjectIds { get; } = host.Members("P:Rhino.DocObjects.RhinoObject.Id");

    internal ImmutableArray<ISymbol> AttributeEdits { get; } = [
        .. host.Type("T:Rhino.DocObjects.ObjectAttributes")?.GetMembers().OfType<IMethodSymbol>().Where(static method =>
            method is { MethodKind: MethodKind.Ordinary, IsStatic: false, Name:
                "Transform" or "SetCustomSectionStyle" or "RemoveCustomSectionStyle" or "SetCustomLinetype" or "RemoveCustomLinetype" or "SetDisplayModeOverride"
                or "RemoveDisplayModeOverride" or "AddHideInDetailOverride" or "RemoveHideInDetailOverride" or "SetActiveInViewportOverrides" or "AddActiveInViewportOverride"
                or "RemoveActiveInViewportOverride" or "SetObjectFrame" or "ClearRenderingAttributes" or "AddToGroup" or "RemoveFromGroup" or "RemoveFromAllGroups"
                or "SetUserString" or "DeleteUserString" or "DeleteAllUserStrings" }) ?? [],
    ];

    internal ImmutableArray<ISymbol> Commits { get; } = host.Members(
        "O:Rhino.DocObjects.RhinoObject.CommitChanges", "O:Rhino.DocObjects.Tables.ObjectTable.ModifyAttributes", "O:Rhino.DocObjects.Tables.ObjectTable.Replace");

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
        (Command: "Render", Members: host.Members("M:Rhino.Render.RenderPipeline.Render")),
        (Command: "CloseRenderWindow", Members: host.Members("M:Rhino.Render.RenderPipeline.CloseWindow")),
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

    internal ImmutableArray<ISymbol> ObjectEdits { get; } = [
        .. host.Type("T:Rhino.DocObjects.Tables.ObjectTable")?.GetMembers().OfType<IMethodSymbol>().Where(static method =>
            method is { MethodKind: MethodKind.Ordinary, IsStatic: false }
            && (method.Name.StartsWith("Add", StringComparison.Ordinal)
                || method.Name is "Delete" or "DeleteGrip" or "DeleteGrips" or "Duplicate" or "GripUpdate" or "ModifyAttributes" or "ModifyRenderMaterial"
                    or "ModifyTextureMapping" or "Replace" or "ReplaceInstanceObject" or "Transform" or "TransformWithHistory" or "Undelete" or "Purge"
                    or "Hide" or "Show" or "Lock" or "Unlock")) ?? [],
    ];

    // --- [THREADS]

    internal ImmutableArray<ISymbol> Blocking { get; } = host.Members("O:Rhino.RhinoApp.InvokeAndWait", "O:Eto.Forms.Application.Invoke");

    internal ImmutableArray<ISymbol> Posting { get; } = host.Members("O:Eto.Forms.Application.InvokeAsync");

    internal ImmutableArray<ISymbol> Posts => field.IsDefault ? field = [.. Posting, .. host.Members("O:Eto.Forms.Application.AsyncInvoke")] : field;

    internal ImmutableArray<ISymbol> Dispatchers
        => field.IsDefault ? field = [.. Blocking, .. Posts, .. host.Members("O:Rhino.RhinoApp.InvokeOnUiThread")] : field;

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

    internal ImmutableArray<ISymbol> ThreadBound { get; } = host.Members(
        "M:Rhino.Runtime.InProcess.RhinoCore.Run", "M:Rhino.Runtime.InProcess.RhinoCore.RaiseIdle", "M:Rhino.Runtime.InProcess.RhinoCore.DoIdle",
        "M:Rhino.Runtime.InProcess.RhinoCore.DoEvents", "O:Rhino.Runtime.InProcess.RhinoCore.InvokeInHostContext", "M:Rhino.Runtime.Skin.OpenNewDocument(System.String)",
        "M:Eto.Forms.Application.RunIteration",
        "O:Rhino.Display.ViewRecorder.Start", "O:Rhino.Display.ViewRecorder.StartScreenRegion", "O:Rhino.Runtime.Notifications.Notification.ExecuteAssemblyProtectedCode",
        "O:Rhino.Runtime.Notifications.Notification.ShowModal",
            "O:Rhino.Runtime.Notifications.Notification.HideModal", "O:Rhino.Runtime.Notifications.Notification.RemoveMetadata");

    internal ImmutableArray<ISymbol> Watchers { get; } = [.. host.Type("T:Rhino.EventWatcher")?.GetMembers().OfType<IEventSymbol>() ?? []];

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
           })?.AllInterfaces.Any(static face => face.SpecialType is SpecialType.System_IDisposable) is true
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
            .Where(static member => member is IMethodSymbol { IsStatic: true, Parameters.IsEmpty: true, ReturnType.SpecialType: SpecialType.System_Boolean })
            .Except(host.Members("M:System.OperatingSystem.IsMacOS"), SymbolEqualityComparer.Default) ?? [],
        .. host.Members(
            "P:Rhino.Runtime.HostUtils.RunningOnWindows", "P:Rhino.Runtime.HostUtils.RunningOnLinux", "P:Rhino.Runtime.HostUtils.RunningOniOS",
            "P:Eto.Platform.IsWpf", "P:Eto.Platform.IsWinForms", "P:Eto.OperatingSystemPlatform.IsWindows", "P:Eto.OperatingSystemPlatform.IsLinux"),
    ];

    internal INamedTypeSymbol? Supported { get; } = host.Type("T:System.Runtime.Versioning.SupportedOSPlatformAttribute");

    internal INamedTypeSymbol? Unsupported { get; } = host.Type("T:System.Runtime.Versioning.UnsupportedOSPlatformAttribute");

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

    internal ImmutableDictionary<ISymbol, ISymbol> Closes { get; } = (
        from open in host.Members(
            "O:Rhino.Display.DisplayPipeline.PushModelTransform", "O:Rhino.Display.DisplayPipeline.PushDepthTesting", "O:Rhino.Display.DisplayPipeline.PushDepthWriting",
            "O:Rhino.Display.DisplayPipeline.PushClipTesting", "O:Rhino.Display.DisplayPipeline.PushCullFaceMode", "O:Rhino.Display.DisplayPipeline.Push2dProjection",
            "O:Rhino.Runtime.ViewCaptureWriter.PushClipPath", "O:Rhino.FileIO.TextLog.PushIndent", "O:Rhino.Render.RenderContent.BeginChange",
            "O:Rhino.Render.PostEffects.PostEffect.BeginChange", "O:Rhino.Render.RenderMaterialTable.BeginChange", "O:Rhino.Render.RenderEnvironmentTable.BeginChange",
            "O:Rhino.Render.RenderTextureTable.BeginChange", "O:Rhino.RhinoDoc.BeginUndoRecord", "O:Rhino.FileIO.BinaryArchiveWriter.BeginWrite3dmChunk",
            "O:Rhino.FileIO.BinaryArchiveReader.BeginRead3dmChunk", "P:Rhino.DocObjects.Tables.ViewTable.RedrawEnabled", "P:Rhino.RhinoDoc.UndoRecordingEnabled",
            "P:Grasshopper2.Doc.SolutionServer.EnableSolutions")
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

    // --- [GEOMETRY]

    internal ImmutableArray<ISymbol> Collapses { get; } = host.Members("O:Rhino.Geometry.Mesh.CollapseFacesByEdgeLength");

    internal ImmutableArray<ISymbol> Unsets { get; } = [
        .. host.Members("F:Rhino.RhinoMath.UnsetValue", "F:Rhino.RhinoMath.UnsetSingle", "F:Rhino.RhinoMath.UnsetIntIndex"),
        .. host.Type("T:Rhino.Geometry.Point3d")?.ContainingNamespace.GetTypeMembers().Where(static type => type.TypeKind is TypeKind.Struct)
            .SelectMany(static type => type.GetMembers("Unset").Where(member => member.IsStatic && Same(type, Typed(member)))) ?? [],
    ];

    internal ImmutableArray<ISymbol> UnsetResults { get; } = host.Members(
        "P:Rhino.Geometry.Interval.Min", "P:Rhino.Geometry.Interval.Max", "O:Rhino.Geometry.Interval.ParameterAt", "M:Rhino.Geometry.Interval.NormalizedParameterAt(System.Double)",
        "M:Rhino.Geometry.Vector3d.VectorAngle(Rhino.Geometry.Vector3d,Rhino.Geometry.Vector3d)",
        "M:Rhino.Geometry.Vector3d.VectorAngle(Rhino.Geometry.Vector3d,Rhino.Geometry.Vector3d,Rhino.Geometry.Plane)",
        "M:Rhino.Geometry.Arc.ClosestParameter(Rhino.Geometry.Point3d)", "P:Rhino.Geometry.Box.Area", "P:Rhino.Geometry.Box.Volume");

    internal ImmutableArray<ISymbol> ReductionObservers { get; } = host.Members(
        "P:Rhino.Geometry.ReduceMeshParameters.CancelToken", "P:Rhino.Geometry.ReduceMeshParameters.ProgressReporter");

    internal ImmutableArray<ISymbol> Sweeps { get; } = host.Members(
        "O:Rhino.Geometry.SweepOneRail.PerformSweep", "O:Rhino.Geometry.SweepOneRail.PerformSweepRefit", "O:Rhino.Geometry.SweepOneRail.PerformSweepRebuild",
        "O:Rhino.Geometry.SweepTwoRail.PerformSweep", "O:Rhino.Geometry.SweepTwoRail.PerformSweepRefit", "O:Rhino.Geometry.SweepTwoRail.PerformSweepRebuild");

    internal ImmutableArray<ISymbol> SweepTolerances { get; } = host.Members(
        "P:Rhino.Geometry.SweepOneRail.SweepTolerance", "P:Rhino.Geometry.SweepOneRail.AngleToleranceRadians",
        "P:Rhino.Geometry.SweepTwoRail.SweepTolerance", "P:Rhino.Geometry.SweepTwoRail.AngleToleranceRadians");

    internal ImmutableArray<ISymbol> LegacySweeper { get; } = host.Members("P:Rhino.Geometry.SweepTwoRail.UseLegacySweeper");

    internal ImmutableArray<ISymbol> RailSweeps
        => field.IsDefault ? field = [.. Sweeps.Where(sweep => LegacySweeper.Any(legacy => Same(legacy.ContainingType, sweep.ContainingType)))] : field;

    internal ImmutableArray<(ImmutableArray<ISymbol> Outputs, ImmutableArray<ISymbol> Requests)> Requested { get; } = [
        (host.Members("P:Rhino.Geometry.MeshSplitOptions.OpenCutEnds"), host.Members("P:Rhino.Geometry.MeshSplitOptions.RequestOpenCutEnds")),
        (host.Members("P:Rhino.Geometry.MeshBooleanOptions.UnmergedResultPairs",
            "P:Rhino.Geometry.MeshBooleanOptions.OpenResults", "P:Rhino.Geometry.MeshBooleanOptions.FailedInputPairs"),
            host.Members("P:Rhino.Geometry.MeshBooleanOptions.RequestReport")),
    ];

    internal ImmutableArray<ISymbol> GeometryEdits
        => field.IsDefault
            ? field = host.Members([
                .. from row in s_shaping
                   from edit in row.Edits
                   select $"O:Rhino.Geometry.{row.Owner}.{edit}",
                "M:Rhino.Geometry.Surface.Extend(System.Int32,Rhino.Geometry.Interval)",
            ])
            : field;

    internal ImmutableHashSet<ISymbol> NullResults => field ??= [with(SymbolEqualityComparer.Default), .. host.Members(s_nullIds.Value)];

    internal ImmutableArray<ISymbol> EmptyResults { get; } = host.Members("O:Rhino.Geometry.Curve.JoinCurves");

    internal ImmutableArray<ISymbol> MissingIndexes { get; } = host.Members(
        "O:Grasshopper2.Geometry.SpatialTree.SpatialTree`1.NearestItem", "O:Grasshopper2.Geometry.SpatialTree.SpatialTree`1.FurthestItem");

    // --- [OPERATIONS]

    internal bool EtoMember(ISymbol member) => Control is { } control && !member.IsStatic && Derives(member.ContainingType, control);

    internal bool Bound(ISymbol member) => EtoMember(member) || Among(member, ThreadBound);

    internal bool InterfaceType(ITypeSymbol? type)
        => type?.ContainingNamespace is { } space && Containers(host.Compilation.GetCompilationNamespace(space)).Any(held => Same(held, _interface));

    internal bool TableIndex(IParameterSymbol parameter) => IndexParameters.Contains(parameter.OriginalDefinition);

    private static ImmutableDictionary<ISymbol, ImmutableArray<ISymbol>> Pairs(IEnumerable<(ISymbol Key, ISymbol Value)> rows)
        => rows.GroupBy(static row => row.Key, static row => row.Value, SymbolEqualityComparer.Default)
            .ToImmutableDictionary(static row => row.Key, static row => row.ToImmutableArray(), SymbolEqualityComparer.Default);

    private static readonly Lazy<ImmutableArray<string>> s_nullIds = new(static () => {
        using StreamReader ids = new(typeof(RhinoSdk).Assembly.GetManifestResourceStream("NullResults.txt"));
        return [.. ids.ReadToEnd().Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries)];
    });
}

internal sealed class GrasshopperSdk(Host host) {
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

    internal INamedTypeSymbol? Component { get; } = host.Type("T:Grasshopper2.Components.Component");

    internal INamedTypeSymbol? DataAccess { get; } = host.Type("T:Grasshopper2.Components.IDataAccess");

    internal INamedTypeSymbol? DocumentObject { get; } = host.Type("T:Grasshopper2.Doc.IDocumentObject");

    internal INamedTypeSymbol? Reader { get; } = host.Type("T:GrasshopperIO.IReader");

    internal ImmutableArray<ISymbol> Stores { get; } = host.Members("M:Grasshopper2.Doc.DocumentObject.Store(GrasshopperIO.IWriter)");

    internal ImmutableArray<ISymbol> Restorations { get; } = host.Members("O:GrasshopperIO.IO.RegisterRestorableType");

    internal ImmutableArray<ISymbol> Constructions { get; } = host.Members($"O:{typeof(Type).FullName}.{nameof(Type.MakeGenericType)}");

    private ImmutableArray<ISymbol> Definitions { get; } = host.Members($"M:{typeof(Type).FullName}.{nameof(Type.GetGenericTypeDefinition)}");

    internal bool OpenType(IOperation value)
        => value is ITypeOfOperation { TypeOperand: INamedTypeSymbol { IsUnboundGenericType: true } }
            || (value is IInvocationOperation call && Among(call.TargetMethod, Definitions));

    // --- [THREADS]

    internal ImmutableArray<ISymbol> Processes { get; } = host.Members("O:Grasshopper2.Components.Component.Process");

    internal ImmutableArray<ISymbol> Hooks { get; } = host.Members("O:Grasshopper2.Components.Component.BeforeProcess", "O:Grasshopper2.Components.Component.PreProcess");

    internal ImmutableArray<ISymbol> Threading { get; } = host.Members("P:Grasshopper2.Components.Component.Threading");

    internal IFieldSymbol? InterfaceThread { get; } = host.Members("F:Grasshopper2.Components.ThreadingState.UiSingleThreaded").OfType<IFieldSymbol>().FirstOrDefault();

    internal ImmutableArray<ISymbol> AnimationProgress { get; } = host.Members("E:Grasshopper2.Animation.AnimationServer.Progress");

    internal ImmutableArray<ISymbol> Waits { get; } = host.Members("O:Grasshopper2.Doc.SolutionServer.StartWait");

    internal ImmutableArray<ISymbol> Parallels { get; } = host.Members(
        $"O:{typeof(Parallel).FullName}.{nameof(Parallel.For)}",
        $"O:{typeof(Parallel).FullName}.{nameof(Parallel.ForEach)}",
        $"O:{typeof(Parallel).FullName}.{nameof(Parallel.Invoke)}",
        $"O:{typeof(ParallelEnumerable).FullName}.{nameof(ParallelEnumerable.AsParallel)}");

    internal ImmutableArray<ISymbol> Budgets { get; } = host.Members("O:Grasshopper2.Parallel.ParallelBudget.For");

    internal ImmutableArray<ISymbol> Tokens { get; } = host.Members("P:Grasshopper2.Doc.Solution.Token");

    // --- [DECLARATIONS]

    internal INamedTypeSymbol? Merit { get; } = host.Type("T:Grasshopper2.Types.Conversion.MeritAttribute");

    internal ImmutableArray<IFieldSymbol> Zilch { get; } = [.. host.Members("F:Grasshopper2.Types.Conversion.Merit.Zilch").OfType<IFieldSymbol>()];

    internal ImmutableArray<ISymbol> Registrations { get; } = host.Members(
        "M:Grasshopper2.Types.Conversion.ConversionServer.TryAddConversion(System.Reflection.MethodInfo)", "O:Grasshopper2.Types.Assistant.TypeAssistantServer.Register");

    internal ImmutableArray<ISymbol> Errors { get; } = host.Members("O:Grasshopper2.Types.Conversion.ConversionRepository.CustomError");

    internal INamedTypeSymbol? Setting { get; } = host.Type("T:Grasshopper2.Settings.Setting`1");

    internal ImmutableArray<ITypeSymbol> Settled { get; } = [
        .. new[] { SpecialType.System_String, SpecialType.System_Boolean, SpecialType.System_Int32,
            SpecialType.System_Single, SpecialType.System_Double, SpecialType.System_DateTime }
            .Select(host.Compilation.GetSpecialType),
        .. host.Members("T:System.Guid", "T:System.TimeSpan", "T:Eto.Drawing.Color",
            "T:Eto.Drawing.SizeF", "T:Eto.Drawing.PointF", "T:Eto.Drawing.RectangleF").OfType<ITypeSymbol>(),
    ];

    internal INamedTypeSymbol? Storable { get; } = host.Type("T:GrasshopperIO.IStorable");

    internal ImmutableArray<ISymbol> SandBox { get; } = host.Members("F:Grasshopper2.Settings.SandBoxChanged");

    internal ImmutableArray<ISymbol> Adders { get; } = host.Members(
        "O:Grasshopper2.Components.InputAdder.Add", "O:Grasshopper2.Components.OutputAdder.Add", "O:Grasshopper2.Components.ModularInputAdder.Add",
        "O:Grasshopper2.Components.ModularInputAdder.AddHidden", "O:Grasshopper2.Components.ModularOutputAdder.Add", "O:Grasshopper2.Components.ComponentParameters.AddInput",
        "O:Grasshopper2.Components.ComponentParameters.AddOutput");

    internal INamedTypeSymbol? Parameter { get; } = host.Type("T:Grasshopper2.Parameters.IParameter");

    // --- [DATA]

    internal ImmutableArray<ISymbol> InputDeclarations { get; } = host.Members("O:Grasshopper2.Components.Component.AddInputs");

    internal INamedTypeSymbol? InputAdder { get; } = host.Type("T:Grasshopper2.Components.InputAdder");

    internal ImmutableArray<ISymbol> UnitScales { get; } = host.Members("O:Grasshopper2.Components.IDataAccess.GetUnitScaling");

    private readonly ImmutableArray<(ISymbol Access, ISymbol Read, ImmutableArray<ISymbol> Others)> _access = [
        .. from row in s_accesses
           from access in host.Members(row.Access)
           from read in host.Members(row.Read)
           select (access, read, host.Members(row.Others)),
    ];

    internal ImmutableDictionary<ISymbol, ISymbol> Reads
        => field ??= (from row in _access
                      from member in row.Others.Prepend(row.Read)
                      select (Member: member, row.Access))
            .ToImmutableDictionary(static row => row.Member, static row => row.Access, SymbolEqualityComparer.Default);

    internal ImmutableDictionary<ISymbol, ISymbol> Fits
        => field ??= _access.ToImmutableDictionary(static row => row.Access, static row => row.Read, SymbolEqualityComparer.Default);

    private readonly ImmutableArray<ISymbol> _trees = host.Members(
        "T:Grasshopper2.Data.Tree`1", "T:Grasshopper2.Data.ITree", "T:Grasshopper2.Data.Twig`1", "T:Grasshopper2.Data.ITwig",
        "T:Grasshopper2.Data.Path", "T:Grasshopper2.Data.Paths", "T:Grasshopper2.Data.Modifiers", "T:Grasshopper2.Data.Meta.MetaData");

    internal ImmutableArray<ISymbol> TreeEdits
        => field.IsDefault
            ? field = [
                .. from owner in _trees.OfType<INamedTypeSymbol>()
                   from method in owner.GetMembers().OfType<IMethodSymbol>()
                   where method is { MethodKind: MethodKind.Ordinary, IsStatic: false }
                       && (Same(owner, method.ReturnType) || (Among(method.ReturnType, _trees) && owner.AllInterfaces.Any(face => Same(face, method.ReturnType))))
                   select method,
            ]
            : field;
}

internal sealed class EffectSdk(Host host) {
    internal ImmutableArray<ISymbol> Lifts { get; } = host.Members("O:LanguageExt.IO.lift", "O:LanguageExt.IO.pure");

    internal ImmutableArray<ISymbol> Sequences { get; } = [
        .. host.Members("O:LanguageExt.IOExtensions.op_RightShift").OfType<IMethodSymbol>()
            .Where(method => method.Parameters is [_, { Type: var next }] && !Same(next, host.Type("T:LanguageExt.Lower"))),
    ];

    internal ImmutableArray<ISymbol> Uses { get; } = host.Members("O:LanguageExt.Prelude.use");

    private ImmutableArray<ISymbol> Releases { get; } = [
        .. host.Members("O:LanguageExt.Traits.Final`1.Finally", "O:LanguageExt.Traits.FinalExtensions.Finally"),
        .. host.Releases,
    ];

    internal bool Releasing(IInvocationOperation call, IParameterSymbol parameter)
        => (Among(call.TargetMethod, Uses) && parameter.Ordinal is 1)
        || (Among(call.TargetMethod, Releases) && parameter.Ordinal == call.TargetMethod.Parameters.Length - 1);
}
