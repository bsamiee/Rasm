using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.Documents;

namespace Taraz.Rhino;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class RhinoCommonSymbols(CompilationStart host) {
    private INamespaceSymbol? InterfaceNamespace { get; }
        = host.Type("T:Rhino.UI.Dialogs") is { ContainingNamespace: var container } ? host.Compilation.GetCompilationNamespace(container) : null;

    private INamedTypeSymbol? Variant { get; } = host.Type("T:Rhino.Render.Variant");
    internal Guid? AssemblyId { get; } = FindAttribute(host.Compilation.Assembly, host.Type(typeof(System.Runtime.InteropServices.GuidAttribute)))
        is { ConstructorArguments: [{ Value: string text }] } && Guid.TryParse(text, out Guid id) && id != Guid.Empty ? id : null;
    internal INamedTypeSymbol? Document { get; } = host.Type("T:Rhino.RhinoDoc");
    internal INamedTypeSymbol? App { get; } = host.Type("T:Rhino.RhinoApp");
    internal INamedTypeSymbol? CommandStyle { get; } = host.Type("T:Rhino.Commands.CommandStyleAttribute");
    internal INamedTypeSymbol? RhinoObject { get; } = host.Type("T:Rhino.DocObjects.RhinoObject");
    internal INamedTypeSymbol? Geometry { get; } = host.Type("T:Rhino.Geometry.GeometryBase");
    internal INamedTypeSymbol? Conduit { get; } = host.Type("T:Rhino.Display.DisplayConduit");
    internal INamedTypeSymbol? Control { get; } = host.Type("T:Eto.Forms.Control");

    internal ImmutableArray<ISymbol> MacTests { get; } = host.Members(
        "M:System.OperatingSystem.IsMacOS", "P:Rhino.Runtime.HostUtils.RunningOnOSX", "P:Eto.Platform.IsMac", "P:Eto.OperatingSystemPlatform.IsMac");

    internal Mutations Edits => field ??= host.Table(static start => new Mutations(start));

    // --- [DOCUMENTS]

    internal ImmutableArray<ISymbol> ActiveDocument { get; } = host.Members("P:Rhino.RhinoDoc.ActiveDoc");

    internal ImmutableArray<ISymbol> ValueEqualities { get; } = host.Members(
        "M:System.Object.Equals(System.Object,System.Object)", "M:System.Object.Equals(System.Object)", "M:System.IEquatable`1.Equals(`0)");

    internal ImmutableArray<ISymbol> Equalities
        => field.IsDefault ? field = [.. host.Members("M:System.Object.ReferenceEquals(System.Object,System.Object)"), .. ValueEqualities] : field;

    internal ImmutableArray<ISymbol> MainWindow { get; } = host.Members("P:Rhino.UI.RhinoEtoApp.MainWindow");
    internal ImmutableArray<ISymbol> DocumentWindow { get; } = host.Members("O:Rhino.UI.RhinoEtoApp.MainWindowForDocument");
    internal ImmutableArray<ISymbol> Serials { get; } = host.Members("P:Rhino.RhinoDoc.RuntimeSerialNumber");
    internal ImmutableArray<ISymbol> Headless { get; } = host.Members("O:Rhino.RhinoDoc.CreateHeadless", "O:Rhino.RhinoDoc.OpenHeadless");
    internal ImmutableArray<ISymbol> Objects { get; } = host.Members("P:Rhino.RhinoDoc.Objects");
    internal ImmutableArray<ISymbol> RuntimeData { get; } = host.Members("P:Rhino.RhinoDoc.RuntimeData");
    internal ImmutableArray<ISymbol> ObjectStates { get; } = host.Members("P:Rhino.DocObjects.RhinoObject.Attributes", "P:Rhino.DocObjects.RhinoObject.Geometry");

    private INamespaceSymbol? TableNamespace => field ??= Objects.OfType<IPropertySymbol>().FirstOrDefault()?.Type.ContainingNamespace;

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

    internal bool IsTableMember(ISymbol member) => member.ContainingType is { } owner && TableTypes.Contains(owner);

    internal IOperation? DocumentOrigin(DataFlow flow, IOperation value)
        => flow.ReachingDefinitions(value, step => step is IPropertyReferenceOperation { Instance: var owner, Property: var serial } && IsOneOf(serial, Serials) ? owner : null)
            is [var document] ? document : null;

    // --- [COMMANDS]

    internal ImmutableArray<ISymbol> RunCommand { get; } = host.Members("M:Rhino.Commands.Command.RunCommand(Rhino.RhinoDoc,Rhino.Commands.RunMode)");
    internal IFieldSymbol? ScriptRunner { get; } = host.Member("F:Rhino.Commands.Style.ScriptRunner") as IFieldSymbol;
    internal ImmutableArray<ISymbol> CommandLineEvents { get; } = [
        .. host.Type("T:Rhino.Input.CommandLineEvents")?.GetMembers().OfType<IEventSymbol>().Where(static raised => raised.IsStatic) ?? [],
    ];
    internal ImmutableArray<ISymbol> CommandInput { get; } = host.Members(
        "M:Rhino.RhinoApp.PostEnterEvent(System.UInt32,System.Boolean)", "M:Rhino.RhinoApp.PostCancelEvent(System.UInt32)",
        "M:Rhino.RhinoApp.ExecuteCommand(Rhino.RhinoDoc,System.String)", "M:Rhino.RhinoApp.SendKeystrokes(System.String,System.Boolean)");
    internal ImmutableArray<ISymbol> Deletions { get; } = host.Members("E:Rhino.RhinoDoc.DeleteRhinoObject");

    internal ImmutableArray<ISymbol> UndoRecords { get; } = host.Members("O:Rhino.RhinoDoc.BeginUndoRecord");

    // --- [THREADS]

    internal ImmutableArray<ISymbol> BlockingDispatchers { get; } = host.Members("O:Rhino.RhinoApp.InvokeAndWait", "O:Eto.Forms.Application.Invoke");
    internal ImmutableArray<ISymbol> AwaitableDispatchers { get; } = host.Members("O:Eto.Forms.Application.InvokeAsync");
    internal ImmutableArray<ISymbol> FrameDispatchers { get; } = host.Members("O:Rhino.RhinoApp.InvokeOnUiThread", "O:Rhino.RhinoApp.InvokeAndWait");

    internal ImmutableArray<ISymbol> AsynchronousDispatchers => field.IsDefault ? field = [
        .. AwaitableDispatchers,
        .. host.Members("O:Eto.Forms.Application.AsyncInvoke", "O:Grasshopper2.Extensions.EtoFormsMenuExtensionMethods.DelayedInvoke"),
    ] : field;

    internal ImmutableHashSet<ISymbol> Dispatchers
        => field ??= [with(DeclarationComparer.s_shared), .. BlockingDispatchers, .. AsynchronousDispatchers, .. FrameDispatchers];

    internal ImmutableArray<ISymbol> Waits { get; } = host.Members(
        "O:System.Threading.Tasks.Task.Wait", "P:System.Threading.Tasks.Task`1.Result", "O:System.Runtime.CompilerServices.TaskAwaiter.GetResult",
        "O:System.Runtime.CompilerServices.TaskAwaiter`1.GetResult", "O:System.Runtime.CompilerServices.ConfiguredTaskAwaitable.ConfiguredTaskAwaiter.GetResult",
        "O:System.Runtime.CompilerServices.ConfiguredTaskAwaitable`1.ConfiguredTaskAwaiter.GetResult");

    internal TaskFacts Tasks { get; } = host.Table(static start => new TaskFacts(start));
    internal ImmutableArray<ISymbol> Disposals { get; } = host.Members("M:System.IDisposable.Dispose", "M:System.IAsyncDisposable.DisposeAsync");

    internal ImmutableArray<ISymbol> TaskLaunches { get; } = host.Members(
        $"O:{typeof(TaskFactory).FullName}.{nameof(TaskFactory.StartNew)}", $"O:{typeof(TaskFactory<>).FullName}.{nameof(TaskFactory<>.StartNew)}");

    internal ImmutableArray<ISymbol> Backgrounds => field.IsDefault ? field = [
        .. TaskLaunches,
        .. host.Members(
            $"O:{typeof(Task).FullName}.{nameof(Task.Run)}",
            $"O:{typeof(ThreadPool).FullName}.{nameof(ThreadPool.QueueUserWorkItem)}",
            $"O:{typeof(ThreadPool).FullName}.{nameof(ThreadPool.UnsafeQueueUserWorkItem)}",
            $"O:{typeof(ThreadPool).FullName}.{nameof(ThreadPool.RegisterWaitForSingleObject)}",
            $"O:{typeof(ThreadPool).FullName}.{nameof(ThreadPool.UnsafeRegisterWaitForSingleObject)}"),
        .. host.Type(typeof(Thread))?.InstanceConstructors ?? [],
    ] : field;

    internal ImmutableArray<ISymbol> ParallelLoops { get; } = host.Members(
        $"O:{typeof(Parallel).FullName}.{nameof(Parallel.For)}", $"O:{typeof(Parallel).FullName}.{nameof(Parallel.ForEach)}",
        $"O:{typeof(Parallel).FullName}.{nameof(Parallel.Invoke)}", "O:System.Threading.Tasks.Parallel.ForAsync", "O:System.Threading.Tasks.Parallel.ForEachAsync");

    internal ImmutableHashSet<ISymbol> Workers
        => field ??= [with(DeclarationComparer.s_shared), .. Backgrounds, .. ParallelLoops, .. host.Members($"O:{typeof(Timer).FullName}.#ctor", "O:System.TimeProvider.CreateTimer")];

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

    private readonly ImmutableArray<ISymbol> _watcherConstructor = host.Members("M:Rhino.EventWatcher.#ctor(System.Boolean)");
    private readonly ImmutableArray<ISymbol> _includesHeadless = host.Members("P:Rhino.EventWatcher.IncludeHeadlessDocuments");
    internal ImmutableArray<ISymbol> Watchers { get; } = [.. host.Type("T:Rhino.EventWatcher")?.GetMembers().OfType<IEventSymbol>() ?? []];
    internal ImmutableArray<ISymbol> InvokeRequired { get; } = host.Members("P:Rhino.RhinoApp.InvokeRequired");
    internal ImmutableArray<ISymbol> IsOnMainThread { get; } = host.Members("P:Rhino.RhinoApp.IsOnMainThread", "P:Eto.Forms.Application.IsUIThread");

    internal bool ScriptsSynchronously(INamedTypeSymbol type)
        => BaseTypesAndSelf(type).Select(owner => FindAttribute(owner, CommandStyle)).FirstOrDefault(static attribute => attribute is not null)
            ?.ConstructorArguments is [{ Value: int flags }] && ScriptRunner?.ConstantValue is int runner && (flags & runner) is not 0;

    internal bool TestsThread(IOperation operation) => TargetSymbol(operation) is var member && (IsOneOf(member, InvokeRequired) || IsOneOf(member, IsOnMainThread));

    // --- [GEOMETRY]

    internal ImmutableArray<ISymbol> Sweeps { get; } = [
        .. host.Members("T:Rhino.Geometry.SweepOneRail", "T:Rhino.Geometry.SweepTwoRail").OfType<INamedTypeSymbol>()
            .SelectMany(static type => GetMethods(type, "PerformSweep", "PerformSweepRefit", "PerformSweepRebuild")),
    ];

    // --- [QUERIES]

    internal bool? IncludesHeadless(IOperation source, IOperation subscription, DataFlow flow, CancellationToken token) {
        bool Guarded(bool expected)
            => flow.Guarded(subscription, (condition, outcome) => outcome == expected
                && SkipConversions(condition) is IPropertyReferenceOperation { Instance: { } receiver, Property: var property }
                && IsOneOf(property, _includesHeadless) && flow.SameOrigin(source, receiver, static property => HasBackingField(property) && property.IsReadOnly));

        bool? Constructed(IOperation? value)
            => value is IObjectCreationOperation { Constructor: var constructor, Arguments: [{ Value.ConstantValue.Value: bool included }] }
                && IsOneOf(constructor, _watcherConstructor) ? included : null;

        IEnumerable<bool?> Modes(IOperation value) {
            if (value is not IMemberReferenceOperation { Member: var member } || member is not (IFieldSymbol { IsReadOnly: true }
                or IPropertySymbol { IsReadOnly: true, GetMethod: { IsVirtual: false, IsOverride: false } }) || !HasBackingField(member)
                || member.DeclaringSyntaxReferences is not [var reference]) return [Constructed(value)];

            ExpressionSyntax? initial = reference.GetSyntax(token) switch {
                VariableDeclaratorSyntax field => field.Initializer?.Value,
                PropertyDeclarationSyntax property => property.Initializer?.Value,
                _ => null,
            };
            bool? fallback = initial is null ? null : Constructed(host.Operation(initial, token));
            IEnumerable<bool?> At(IOperation site, DataFlow path) {
                (ImmutableArray<IOperation> writes, bool entered) = path.Before(site, step =>
                    step is ISimpleAssignmentOperation { Target: IMemberReferenceOperation write } && IsSame(write.Member, member));
                return writes.OfType<ISimpleAssignmentOperation>().Select(write => Constructed(write.Value)).Concat(entered ? [fallback] : []);
            }

            return Root(value) is IConstructorBodyOperation construction && host.Model(construction.Syntax.SyntaxTree).GetDeclaredSymbol(construction.Syntax, token)
                is IMethodSymbol constructor && IsSame(constructor.ContainingType, member.ContainingType) && constructor.IsStatic == member.IsStatic
                ? At(value, flow)
                : (member.IsStatic ? member.ContainingType.StaticConstructors : member.ContainingType.InstanceConstructors).SelectMany(method =>
                    method.DeclaringSyntaxReferences is [var declaration] && host.Operation(declaration.GetSyntax(token), token) is IConstructorBodyOperation body
                        ? At(body, host.Flow(body, ControlFlowGraph.Create(body, token), token)) : [fallback]).DefaultIfEmpty(fallback);
        }

        return Guarded(expected: true) ? true : Guarded(expected: false) ? false
            : flow.ReachingDefinitions(source).SelectMany(Modes).Distinct().ToImmutableArray() switch {
                [false] => false,
                var modes when modes.Contains(true) => true,
                _ => null,
            };
    }

    internal static bool IsPublic(ISymbol member)
        => ContainingSymbols(member).TakeWhile(static symbol => symbol is not INamespaceSymbol).All(static symbol => symbol.DeclaredAccessibility is Accessibility.Public);

    internal static bool IsDiscovered(INamedTypeSymbol type)
        => type is { IsAbstract: false, IsGenericType: false } && IsPublic(type)
        && type.InstanceConstructors.Any(static constructor => constructor is { Parameters.IsEmpty: true, DeclaredAccessibility: Accessibility.Public });

    internal static IEnumerable<ITypeSymbol> Constraints(ITypeParameterSymbol parameter)
        => TraverseBreadthFirst<ITypeSymbol>(parameter.ConstraintTypes, static type => type is ITypeParameterSymbol nested ? nested.ConstraintTypes : [], SymbolEqualityComparer.Default);

    internal bool IsControlMember(ISymbol member)
        => Control is { } control && !member.IsStatic && member is not IMethodSymbol { MethodKind: MethodKind.AnonymousFunction or MethodKind.LocalFunction }
        && InheritsFrom(member.ContainingType, control) && (!IsInSource(member) || (member.IsOverride && OverriddenMembersAndSelf(member).Any(static candidate => !IsInSource(candidate))));

    internal bool IsThreadBound(ISymbol member) => IsControlMember(member) || ThreadBound.Contains(member);

    internal bool IsInterfaceType(ITypeSymbol? type)
        => type?.ContainingNamespace is { } container && ContainingSymbols(host.Compilation.GetCompilationNamespace(container)).Any(ancestor => IsSame(ancestor, InterfaceNamespace));

    internal bool ExcludesVariant(ITypeSymbol? type) {
        bool Excluded(ITypeSymbol candidate)
            => candidate.IsValueType || (candidate is INamedTypeSymbol { TypeKind: TypeKind.Interface or TypeKind.Class or TypeKind.Delegate } or IArrayTypeSymbol
                && Variant is { } variant && !host.Compilation.ClassifyCommonConversion(variant, candidate).IsImplicit);

        return type is ITypeParameterSymbol parameter
            ? parameter.IsValueType || Constraints(parameter).Any(Excluded)
            : type is not null && Excluded(type);
    }

    internal static IOperation? SourceCollection(IOperation element)
        => element switch {
            IArrayElementReferenceOperation read => read.ArrayReference,
            IVariableDeclaratorOperation { Parent: IForEachLoopOperation loop } => loop.Collection,
            _ => null,
        };

    internal (IOperation Value, bool WhenNull)? NullTest(IOperation condition)
        => SkipConversions(condition) switch {
            IIsNullOperation { Operand: var value } => (value, true),
            IIsPatternOperation { Value: var value, Pattern: var pattern } when NullPatternPolarity(pattern) is { } polarity => (value, polarity),
            IPatternOperation pattern when NullPatternPolarity(pattern) is { } polarity && MatchedValue(pattern) is { } value => (value, polarity),
            var test when DataFlow.Compared(test, Equalities) is (var left, var right, var equal) && IsNullConstant(left) != IsNullConstant(right)
                => (IsNullConstant(left) ? right : left, equal),
            _ => null,
        };

    private static bool? NullPatternPolarity(IPatternOperation pattern)
        => pattern switch {
            INegatedPatternOperation negated => !NullPatternPolarity(negated.Pattern),
            IConstantPatternOperation { Value: var constant } when IsNullConstant(constant) => true,
            IDeclarationPatternOperation or ITypePatternOperation or IRecursivePatternOperation {
                PropertySubpatterns.IsEmpty: true, DeconstructionSubpatterns.IsEmpty: true,
            } when IsSame(pattern.NarrowedType, pattern.InputType) => false,
            _ => null,
        };
}
