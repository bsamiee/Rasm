using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.Thinktecture;

namespace Taraz.CSharp;

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class Drops {
    internal static readonly ImmutableArray<OperationKind> s_sites = [OperationKind.ExpressionStatement, OperationKind.SimpleAssignment];

    internal static IInvocationOperation? At(IOperation site)
        => Result(site switch {
            IExpressionStatementOperation { Operation: var value } => value,
            ISimpleAssignmentOperation { Target: IDiscardOperation, Value: var value } => value,
            ISimpleAssignmentOperation { Target: IParameterReferenceOperation { Parameter: var parameter }, Value: var value }
                when parameter.IsDiscard || (string.Equals(parameter.Name, "_", StringComparison.Ordinal) && References(site, parameter).All(IsWrite)) => value,
            _ => null,
        });

    private static IInvocationOperation? Result(IOperation? value)
        => value is null ? null : SkipConversions(value) switch {
            IConditionalAccessOperation { WhenNotNull: var rest } => Result(rest),
            var held => held as IInvocationOperation,
        };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DroppedOutcomeRule() : CompilationStartAnalyzer(Descriptors.DroppedOutcome) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ThinktectureSymbols generated = host.Table(static held => new ThinktectureSymbols(held));
        TestSymbols tests = host.Table(static held => new TestSymbols(held));
        bool Outcome(IMethodSymbol method) => method.ReturnType.SpecialType is SpecialType.System_Boolean || method.ReturnType.AllInterfaces.Any(face => IsSame(face, generated.ValidationError));
        return [
            new AnalyzerAction.Operation(Drops.s_sites, (site, analysis) => {
                if (Drops.At(site) is { TargetMethod: var method } call && Outcome(method)
                    && call.Arguments.Any(static argument => argument.Parameter?.RefKind is RefKind.Out) && !host.Defined(method, analysis.CancellationToken)
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && call.Arguments.Where(static argument => argument.Parameter?.RefKind is RefKind.Out
                        && argument.Value is IDeclarationExpressionOperation { Expression: ILocalReferenceOperation } or ILocalReferenceOperation)
                        .SelectMany(argument => flow.Reads(argument)).Any(read => !Checked(read, tests, flow)))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.DroppedOutcome, call.Syntax.GetLocation(), method.Name));
            }),
        ];
    }

    private static bool Checked(IOperation read, TestSymbols tests, DataFlow flow) {
        AssumedValue missing = new(flow, tests, AssumedValue.Default(read.Type), tested => IsSame(Variable(SkipConversions(tested)), Variable(read)));
        bool Asked(IOperation? condition)
            => (condition is null ? null : SkipConversions(condition)) switch {
                IMemberReferenceOperation { Type.SpecialType: SpecialType.System_Boolean, Instance: { Type.IsValueType: true } subject } => IsSame(Variable(SkipConversions(subject)), Variable(read)),
                IInvocationOperation { Type.SpecialType: SpecialType.System_Boolean, Instance: { Type.IsValueType: true } subject } => IsSame(Variable(SkipConversions(subject)), Variable(read)),
                _ => false,
            };
        return ExplicitParent(read) switch {
            IConditionalAccessOperation { Operation: var held } => SkipConversions(held) == read,
            ICoalesceOperation { Value: var held } => SkipConversions(held) == read,
            ICoalesceAssignmentOperation { Target: var held } => held == read,
            ISwitchExpressionOperation { Value: var held } => SkipConversions(held) == read,
            ISwitchOperation { Value: var held } => SkipConversions(held) == read,
            var test => read.Type?.SpecialType is not SpecialType.System_Boolean
                && (Asked(test) || missing.Truth(test is IArgumentOperation { Parent: var call } ? call : test) is not null),
        } || flow.Guarded(read, (condition, outcome) => missing.Refutes(condition, outcome) || Asked(condition));
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DroppedStructEditRule() : CompilationStartAnalyzer(Descriptors.DroppedStructEdit) {
    private static readonly ImmutableArray<string> s_edits = [
        .. from row in new (string Type, string[] Names)[] {
               ("System.HashCode", ["Add", "AddBytes"]),
               ("System.Threading.SpinWait", ["SpinOnce"]),
               ("System.Drawing.Point", ["Offset"]),
               ("System.Drawing.Rectangle", ["Inflate", "Intersect", "Offset"]),
               ("System.Drawing.RectangleF", ["Inflate", "Intersect", "Offset"]),
               ("Eto.Drawing.Point", ["Offset", "Restrict"]),
               ("Eto.Drawing.PointF", ["Offset", "Restrict", "Rotate"]),
               ("Eto.Drawing.Rectangle", ["Align", "Inflate", "Inset", "Intersect", "Normalize", "Offset", "Restrict", "Union"]),
               ("Eto.Drawing.RectangleF", ["Align", "Inflate", "Inset", "Intersect", "Normalize", "Offset", "Restrict", "Union"]),
               ("Rhino.Geometry.Arc", ["Reverse", "Rotate", "Transform", "Translate", "Trim"]),
               ("Rhino.Geometry.BoundingBox", ["Inflate", "MakeValid", "Transform", "Union"]),
               ("Rhino.Geometry.Box", ["Inflate", "MakeValid", "RepositionBasePlane", "Transform", "Union"]),
               ("Rhino.Geometry.Circle", ["Reverse", "Rotate", "Transform", "Translate"]),
               ("Rhino.Geometry.Cylinder", ["Transform"]),
               ("Rhino.Geometry.Interval", ["Expand", "Grow", "MakeIncreasing", "Reverse", "Swap"]),
               ("Rhino.Geometry.Line", ["Extend", "ExtendThroughBox", "ExtendThroughPointSet", "Flip", "Transform"]),
               ("Rhino.Geometry.MeshFace", ["Repair", "RepairEx", "Set"]),
               ("Rhino.Geometry.Plane", ["Flip", "Rotate", "Transform", "Translate", "UpdateEquation"]),
               ("Rhino.Geometry.Point2d", ["Transform"]),
               ("Rhino.Geometry.Point3d", ["Interpolate", "Transform"]),
               ("Rhino.Geometry.Point3f", ["Transform"]),
               ("Rhino.Geometry.Point4d", ["Transform"]),
               ("Rhino.Geometry.Quaternion", ["Invert", "Set", "SetRotation", "Unitize"]),
               ("Rhino.Geometry.Rectangle3d", ["MakeIncreasing", "RecenterPlane", "Transform"]),
               ("Rhino.Geometry.Sphere", ["Rotate", "Transform", "Translate"]),
               ("Rhino.Geometry.Transform", ["Affineize", "Linearize", "Orthogonalize"]),
               ("Rhino.Geometry.Vector2d", ["Rotate", "Unitize"]),
               ("Rhino.Geometry.Vector2f", ["PerpendicularTo", "Reverse", "Unitize"]),
               ("Rhino.Geometry.Vector3d", ["PerpendicularTo", "Reverse", "Rotate", "Transform", "Unitize"]),
               ("Rhino.Geometry.Vector3f", ["PerpendicularTo", "Reverse", "Rotate", "Transform", "Unitize"]),
           }
           from name in row.Names
           select $"O:{row.Type}.{name}",
    ];

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RuntimeSymbols runtime = host.Table(static held => new RuntimeSymbols(held));
        ImmutableArray<ISymbol> edits = host.Members(s_edits);
        ConcurrentDictionary<IMethodSymbol, bool> editing = new(SymbolEqualityComparer.Default);
        IEnumerable<IOperation> Receivers(IMethodSymbol method, CancellationToken cancellation)
            => from reference in method.DeclaringSyntaxReferences
               from operation in host.Operation(reference.GetSyntax(cancellation), cancellation)?.DescendantsAndSelf() ?? []
               where operation is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }
               from part in Iterate(operation, static held => held is { Type.IsValueType: true, Parent: IMemberReferenceOperation member } && member.Instance == held ? member : null)
               select part;
        bool Edits(IMethodSymbol method, CancellationToken cancellation)
            => TraverseBreadthFirst<IMethodSymbol>([method], held => Receivers(held, cancellation).Select(static part
                    => part is { Type.IsValueType: true, Parent: IInvocationOperation { TargetMethod: { IsReadOnly: false } called, Instance: var instance } } && instance == part
                        ? called.OriginalDefinition : null).OfType<IMethodSymbol>(), SymbolEqualityComparer.Default)
                .Any(held => IsOneOf(held, edits)
                    || Receivers(held, cancellation).Any(static part => IsWrite(part) && part is not IPropertyReferenceOperation { Property.SetMethod.IsReadOnly: true }));
        return [
            new AnalyzerAction.Operation(Drops.s_sites, (site, analysis) => {
                if (Drops.At(site) is {
                    TargetMethod: { IsStatic: false, IsReadOnly: false, ContainingType: { TypeKind: TypeKind.Struct, IsReadOnly: false } owner } method,
                    Instance: { } instance,
                } call
                    && !call.Arguments.Any(static argument => argument.Parameter?.RefKind is RefKind.Out)
                    && Copied(SkipConversions(instance), IsInside<IAnonymousFunctionOperation>(call) || IsInside<ILocalFunctionOperation>(call) ? null : analysis.ContainingSymbol as IMethodSymbol)
                    && !ImplementedInterfaceMembers(method).Any(contract => IsOneOf(contract, runtime.Releases)) && !Addresses(owner)
                    && editing.GetOrAdd(method.OriginalDefinition, held => Edits(held, analysis.CancellationToken)))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.DroppedStructEdit, call.Syntax.GetLocation(), method.Name, instance.Syntax));
            }),
        ];
    }

    private static bool Copied(IOperation instance, IMethodSymbol? writer)
        => instance switch {
            IPropertyReferenceOperation { Property.ReturnsByRef: false } => true,
            IInvocationOperation { TargetMethod.ReturnsByRef: false } => true,
            IConversionOperation { Operand.Type.IsReferenceType: true } => true,
            IFieldReferenceOperation { Field: { IsReadOnly: true } field, Instance: var holder }
                => !(IsSame(writer?.ContainingType, field.ContainingType) && (field.IsStatic
                    ? writer is { MethodKind: MethodKind.StaticConstructor }
                    : writer is { MethodKind: MethodKind.Constructor } or { IsInitOnly: true } && holder is IInstanceReferenceOperation)),
            IFieldReferenceOperation { Instance: { Type.IsValueType: true } holder } => Copied(SkipConversions(holder), writer),
            IParameterReferenceOperation { Parameter.RefKind: RefKind.In or RefKind.RefReadOnlyParameter } => true,
            ILocalReferenceOperation { Local: { IsForEach: true, RefKind: RefKind.None } or { RefKind: RefKind.RefReadOnly } } => true,
            _ => false,
        };

    private static bool Addresses(ITypeSymbol owner)
        => TraverseBreadthFirst<ITypeSymbol>([owner], static type => type is { TypeKind: TypeKind.Struct, SpecialType: SpecialType.None }
                ? type.GetMembers().OfType<IFieldSymbol>().Where(static field => !field.IsStatic).Select(static field => field.Type)
                : [], SymbolEqualityComparer.Default)
            .Any(static type => type is IPointerTypeSymbol or IFunctionPointerTypeSymbol or { SpecialType: SpecialType.System_IntPtr or SpecialType.System_UIntPtr });
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UntestedResultRule() : UntestedResultAnalyzer(Descriptors.UntestedResult) {
    internal override IEnumerable<ResultFamily> Families(CompilationStart host)
        => [
            new(
                host.Members(
                    "P:AppKit.NSScreen.MainScreen", "O:AppKit.NSColor.UsingColorSpace",
                    "P:Metal.IMTLCommandBuffer.BlitCommandEncoder", "P:Metal.IMTLCommandBuffer.ComputeCommandEncoder", "O:Metal.IMTLCommandBuffer.CreateRenderCommandEncoder",
                    "O:Metal.IMTLCommandBuffer.CreateComputeCommandEncoder", "O:Metal.IMTLCommandBuffer.CreateBlitCommandEncoder",
                    "O:Metal.IMTLCommandBuffer.CreateResourceStateCommandEncoder", "M:Metal.IMTLCommandBuffer.CreateAccelerationStructureCommandEncoder",
                    "M:Metal.IMTLDevice.CreateFence",
                    "O:SkiaSharp.SKSurface.Create", "M:SkiaSharp.SKSurface.Snapshot(SkiaSharp.SKRectI)", "O:SkiaSharp.SKImage.FromPixelCopy", "O:SkiaSharp.SKTypeface.OpenStream"),
                [null], host.Members("O:SkiaSharp.HarfBuzz.BlobExtensions.ToHarfBuzzBlob")),
            new(
                host.Members(
                    "O:System.String.IndexOf", "O:System.String.IndexOfAny", "O:System.String.LastIndexOf", "O:System.String.LastIndexOfAny",
                    "O:System.Array.IndexOf", "O:System.Array.LastIndexOf", "O:System.Array.FindIndex", "O:System.Array.FindLastIndex", "O:System.Array.BinarySearch",
                    "O:System.Collections.Generic.List`1.IndexOf", "O:System.Collections.Generic.List`1.LastIndexOf", "O:System.Collections.Generic.List`1.FindIndex",
                    "O:System.Collections.Generic.List`1.FindLastIndex", "O:System.Collections.Generic.List`1.BinarySearch",
                    "O:System.MemoryExtensions.IndexOf", "O:System.MemoryExtensions.IndexOfAny", "O:System.MemoryExtensions.IndexOfAnyExcept",
                    "O:System.MemoryExtensions.LastIndexOf", "O:System.MemoryExtensions.LastIndexOfAny", "O:System.MemoryExtensions.BinarySearch"),
                [-1d], []),
            new(
                host.Members("P:System.Globalization.CultureInfo.LCID"), [4096d],
                host.Members(
                    "M:System.Globalization.CultureInfo.#ctor(System.Int32)", "M:System.Globalization.CultureInfo.#ctor(System.Int32,System.Boolean)",
                    "M:System.Globalization.CultureInfo.GetCultureInfo(System.Int32)")),
        ];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class AllocatedTypeCastRule() : CompilationStartAnalyzer(Descriptors.AllocatedTypeCast) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [
            new AnalyzerAction.MemberReference(host.Members("M:Foundation.NSObject.Alloc(ObjCRuntime.Class)"), (found, analysis) => {
                if (found is IInvocationOperation { TargetMethod: { ReturnType: INamedTypeSymbol made } method })
                    foreach (Diagnostic finding in
                        from value in host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken).Copies(found)
                        where value == found || Variable(value) is not null
                        from wanted in Wanted(value)
                        where InheritsFrom(wanted, made) && !IsSame(wanted, made)
                        select Diagnostic.Create(Descriptors.AllocatedTypeCast, ExplicitParent(value)!.Syntax.GetLocation(), DisplayName(method), made.Name, wanted.Name))
                        analysis.ReportDiagnostic(finding);
            }),
        ];

    private static IEnumerable<ITypeSymbol> Wanted(IOperation value)
        => (ExplicitParent(value) switch {
            IConversionOperation { OperatorMethod: null, Type: { } target } => [target],
            IIsTypeOperation { TypeOperand: var target } => [target],
            IIsPatternOperation { Pattern: var pattern } => Matched(pattern),
            ISwitchExpressionOperation { Value: var subject, Arms: var arms } when SkipConversions(subject) == value => arms.SelectMany(static arm => Matched(arm.Pattern)),
            _ => [],
        }).OfType<ITypeSymbol>();

    private static IEnumerable<ITypeSymbol?> Matched(IPatternOperation pattern)
        => pattern switch {
            INegatedPatternOperation { Pattern: var negated } => Matched(negated),
            IBinaryPatternOperation { LeftPattern: var left, RightPattern: var right } => Matched(left).Concat(Matched(right)),
            IDeclarationPatternOperation { MatchedType: var target } => [target],
            IRecursivePatternOperation { MatchedType: var target } => [target],
            ITypePatternOperation { MatchedType: var target } => [target],
            _ => [],
        };
}
