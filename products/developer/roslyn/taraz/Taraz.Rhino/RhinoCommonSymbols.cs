using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.Documents;

namespace Taraz.Rhino;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class RhinoCommonSymbols(CompilationStart host) {
    private INamespaceSymbol? InterfaceNamespace { get; }
        = host.Type("T:Rhino.UI.Dialogs") is { ContainingNamespace: var container } ? host.Compilation.GetCompilationNamespace(container) : null;

    private INamedTypeSymbol? Variant { get; } = host.Type("T:Rhino.Render.Variant");

    // --- [TYPES]

    internal INamedTypeSymbol? Document { get; } = host.Type("T:Rhino.RhinoDoc");

    internal INamedTypeSymbol? App { get; } = host.Type("T:Rhino.RhinoApp");

    internal INamedTypeSymbol? CommandStyle { get; } = host.Type("T:Rhino.Commands.CommandStyleAttribute");

    internal INamedTypeSymbol? RhinoObject { get; } = host.Type("T:Rhino.DocObjects.RhinoObject");

    internal INamedTypeSymbol? Geometry { get; } = host.Type("T:Rhino.Geometry.GeometryBase");

    internal INamedTypeSymbol? Conduit { get; } = host.Type("T:Rhino.Display.DisplayConduit");

    internal INamedTypeSymbol? Control { get; } = host.Type("T:Eto.Forms.Control");

    internal Mutations Edits => field ??= host.Table(static start => new Mutations(start));

    // --- [DOCUMENTS]

    internal ImmutableArray<ISymbol> ActiveDocument { get; } = host.Members("P:Rhino.RhinoDoc.ActiveDoc");

    internal ImmutableArray<ISymbol> Equalities { get; } = host.Members(
        "M:System.Object.ReferenceEquals(System.Object,System.Object)", "M:System.Object.Equals(System.Object,System.Object)",
        "M:System.Object.Equals(System.Object)", "M:System.IEquatable`1.Equals(`0)");

    internal ImmutableArray<ISymbol> MainWindow { get; } = host.Members("P:Rhino.UI.RhinoEtoApp.MainWindow");

    internal ImmutableArray<ISymbol> DocumentWindow { get; } = host.Members("O:Rhino.UI.RhinoEtoApp.MainWindowForDocument");

    internal ImmutableArray<ISymbol> Serials { get; } = host.Members("P:Rhino.RhinoDoc.RuntimeSerialNumber");

    internal ImmutableArray<ISymbol> Headless { get; } = host.Members("O:Rhino.RhinoDoc.CreateHeadless", "O:Rhino.RhinoDoc.OpenHeadless");

    internal ImmutableArray<ISymbol> Objects { get; } = host.Members("P:Rhino.RhinoDoc.Objects");

    internal ImmutableHashSet<ISymbol> Tables
        => field ??= [
            with(DeclarationComparer.s_shared),
            .. Document?.GetMembers().OfType<IPropertySymbol>().Where(property => !property.IsStatic && IsSame(property.Type.ContainingNamespace, TableNamespace)) ?? [],
        ];

    internal ImmutableHashSet<ITypeSymbol> TableTypes
        => field ??= [
            with(DeclarationComparer.s_shared),
            .. Tables.OfType<IPropertySymbol>().SelectMany(static table => BaseTypesAndSelf(table.Type)).Where(type => IsSame(type.ContainingNamespace, TableNamespace)),
        ];

    private INamespaceSymbol? TableNamespace => field ??= Objects.OfType<IPropertySymbol>().FirstOrDefault()?.Type.ContainingNamespace;

    internal bool IsTableMember(ISymbol member) => member.ContainingType is { } owner && TableTypes.Contains(owner);

    internal ImmutableArray<ISymbol> RuntimeData { get; } = host.Members("P:Rhino.RhinoDoc.RuntimeData");

    internal ImmutableArray<ISymbol> ObjectStates { get; } = host.Members("P:Rhino.DocObjects.RhinoObject.Attributes", "P:Rhino.DocObjects.RhinoObject.Geometry");

    // --- [COMMANDS]

    internal ImmutableArray<ISymbol> RunCommand { get; } = host.Members("M:Rhino.Commands.Command.RunCommand(Rhino.RhinoDoc,Rhino.Commands.RunMode)");

    internal IFieldSymbol? ScriptRunner { get; } = host.Members("F:Rhino.Commands.Style.ScriptRunner").OfType<IFieldSymbol>().FirstOrDefault();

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

    // --- [THREADS]

    internal ImmutableArray<ISymbol> BlockingDispatchers { get; } = host.Members("O:Rhino.RhinoApp.InvokeAndWait", "O:Eto.Forms.Application.Invoke");

    internal ImmutableArray<ISymbol> AwaitableDispatchers { get; } = host.Members("O:Eto.Forms.Application.InvokeAsync");

    internal ImmutableArray<ISymbol> AsynchronousDispatchers => field.IsDefault ? field = [
        .. AwaitableDispatchers,
        .. host.Members("O:Eto.Forms.Application.AsyncInvoke", "O:Grasshopper2.Extensions.EtoFormsMenuExtensionMethods.DelayedInvoke"),
    ] : field;

    internal ImmutableArray<ISymbol> FrameDispatchers { get; } = host.Members("O:Rhino.RhinoApp.InvokeOnUiThread", "O:Rhino.RhinoApp.InvokeAndWait");

    internal ImmutableHashSet<ISymbol> Dispatchers
        => field ??= [with(DeclarationComparer.s_shared), .. BlockingDispatchers, .. AsynchronousDispatchers, .. FrameDispatchers];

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

    internal ImmutableArray<ISymbol> ParallelLoops { get; } = host.Members(
        $"O:{typeof(Parallel).FullName}.{nameof(Parallel.For)}", $"O:{typeof(Parallel).FullName}.{nameof(Parallel.ForEach)}",
        $"O:{typeof(Parallel).FullName}.{nameof(Parallel.Invoke)}", "O:System.Threading.Tasks.Parallel.ForAsync", "O:System.Threading.Tasks.Parallel.ForEachAsync");

    internal ImmutableArray<ISymbol> CoreThreadOperations { get; } = host.Members(
        "M:Rhino.Runtime.InProcess.RhinoCore.Run", "M:Rhino.Runtime.InProcess.RhinoCore.RaiseIdle", "M:Rhino.Runtime.InProcess.RhinoCore.DoIdle",
        "M:Rhino.Runtime.InProcess.RhinoCore.DoEvents", "O:Rhino.Runtime.InProcess.RhinoCore.InvokeInHostContext");

    internal ImmutableHashSet<ISymbol> ThreadBound => field ??= [
        with(DeclarationComparer.s_shared), .. CoreThreadOperations,
        .. host.Members(
            "M:Rhino.Runtime.Skin.OpenNewDocument(System.String)", "M:Eto.Forms.Application.RunIteration",
            "O:Rhino.Display.ViewRecorder.Start", "O:Rhino.Display.ViewRecorder.StartScreenRegion", "O:Rhino.Runtime.Notifications.Notification.ExecuteAssemblyProtectedCode",
            "O:Rhino.Runtime.Notifications.Notification.ShowModal", "O:Rhino.Runtime.Notifications.Notification.HideModal", "O:Rhino.Runtime.Notifications.Notification.RemoveMetadata",
            "O:Rhino.Geometry.ClippingDrawingInputs.AddFromDocument", "O:Grasshopper2.Doc.FileUtility.PickNewSaveBackupFolder",
            "P:Grasshopper2.Components.Standard.ConstraintEquations.Network", "P:Grasshopper2.Components.Standard.ConstraintGeometry.Sketch"),
    ];

    internal ImmutableArray<ISymbol> Watchers { get; } = [.. host.Type("T:Rhino.EventWatcher")?.GetMembers().OfType<IEventSymbol>() ?? []];

    internal ImmutableArray<ISymbol> InvokeRequired { get; } = host.Members("P:Rhino.RhinoApp.InvokeRequired");

    internal ImmutableArray<ISymbol> IsOnMainThread { get; } = host.Members("P:Rhino.RhinoApp.IsOnMainThread", "P:Eto.Forms.Application.IsUIThread");

    internal bool TestsThread(IOperation operation) => TargetSymbol(operation) is var member && (IsOneOf(member, InvokeRequired) || IsOneOf(member, IsOnMainThread));

    // --- [HOSTS]

    internal ImmutableArray<ISymbol> MacTests { get; } = host.Members(
        "M:System.OperatingSystem.IsMacOS", "P:Rhino.Runtime.HostUtils.RunningOnOSX", "P:Eto.Platform.IsMac", "P:Eto.OperatingSystemPlatform.IsMac");

    // --- [GEOMETRY]

    internal ImmutableArray<ISymbol> Sweeps { get; } = host.Members(
        "O:Rhino.Geometry.SweepOneRail.PerformSweep", "O:Rhino.Geometry.SweepOneRail.PerformSweepRefit", "O:Rhino.Geometry.SweepOneRail.PerformSweepRebuild",
        "O:Rhino.Geometry.SweepTwoRail.PerformSweep", "O:Rhino.Geometry.SweepTwoRail.PerformSweepRefit", "O:Rhino.Geometry.SweepTwoRail.PerformSweepRebuild");

    internal ImmutableArray<ISymbol> SweepTolerances { get; } = host.Members(
        "P:Rhino.Geometry.SweepOneRail.SweepTolerance", "P:Rhino.Geometry.SweepOneRail.AngleToleranceRadians",
        "P:Rhino.Geometry.SweepTwoRail.SweepTolerance", "P:Rhino.Geometry.SweepTwoRail.AngleToleranceRadians");

    // --- [OPERATIONS]

    internal bool IsControlMember(ISymbol member)
        => Control is { } control && !member.IsStatic && member is not IMethodSymbol { MethodKind: MethodKind.AnonymousFunction or MethodKind.LocalFunction }
        && InheritsFrom(member.ContainingType, control) && (!IsInSource(member) || (member.IsOverride && OverriddenMembersAndSelf(member).Any(static candidate => !IsInSource(candidate))));

    internal ImmutableHashSet<ISymbol> Workers
        => field ??= [with(DeclarationComparer.s_shared), .. Backgrounds, .. ParallelLoops, .. host.Members($"O:{typeof(Timer).FullName}.#ctor", "O:System.TimeProvider.CreateTimer")];

    internal bool IsThreadBound(ISymbol member) => IsControlMember(member) || ThreadBound.Contains(member);

    internal bool IsInterfaceType(ITypeSymbol? type)
        => type?.ContainingNamespace is { } container && ContainingSymbols(host.Compilation.GetCompilationNamespace(container)).Any(ancestor => IsSame(ancestor, InterfaceNamespace));

    internal bool ExcludesVariant(ITypeSymbol? type) {
        bool Excluded(ITypeSymbol candidate)
            => candidate.IsValueType || (candidate is INamedTypeSymbol { TypeKind: TypeKind.Interface or TypeKind.Class or TypeKind.Delegate } or IArrayTypeSymbol
                && Variant is { } variant && !host.Compilation.ClassifyCommonConversion(variant, candidate).IsImplicit);

        return type is ITypeParameterSymbol parameter
            ? parameter.IsValueType || TraverseBreadthFirst<ITypeSymbol>(parameter.ConstraintTypes,
                static constraint => constraint is ITypeParameterSymbol nested ? nested.ConstraintTypes : [], SymbolEqualityComparer.Default).Any(Excluded)
            : type is not null && Excluded(type);
    }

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

    internal static bool? NullPatternPolarity(IPatternOperation pattern)
        => pattern switch {
            INegatedPatternOperation negated => NullPatternPolarity(negated.Pattern) is { } inner ? !inner : null,
            IConstantPatternOperation { Value: var constant } when IsNullConstant(constant) => true,
            IDeclarationPatternOperation or ITypePatternOperation or IRecursivePatternOperation {
                PropertySubpatterns.IsEmpty: true, DeconstructionSubpatterns.IsEmpty: true,
            } when IsSame(pattern.NarrowedType, pattern.InputType) => false,
            _ => null,
        };

    internal static bool IsCaught(IOperation operation)
        => FirstAncestor<ITryOperation>(operation, attempt => !attempt.Catches.IsEmpty && attempt.Body.Syntax.Span.Contains(operation.Syntax.Span)) is not null;

    internal static bool HasOverride(ITypeSymbol? type, ImmutableArray<ISymbol> members)
        => members.Any(baseMember => BaseTypesAndSelf(type).SelectMany(ancestor => ancestor.GetMembers(baseMember.Name))
            .Any(member => member.IsOverride && OverriddenMembersAndSelf(member).Any(overridden => IsSame(overridden, baseMember))));
}
