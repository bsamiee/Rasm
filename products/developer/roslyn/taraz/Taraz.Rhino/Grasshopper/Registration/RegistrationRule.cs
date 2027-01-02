using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.Grasshopper.Registration;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class RegistrationRule() : CompilationStartAnalyzer(Descriptors.RejectedDeclaration, Descriptors.UnstoredObject) {
    private static readonly ImmutableArray<string> s_directions = ["Input", "Output"];

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        GrasshopperSymbols sdk = host.Table(static host => new GrasshopperSymbols(host));
        if (sdk.Merit is null && sdk.Setting is null && sdk.Parameter is null && sdk.DocumentObject is null && host.Type("T:Grasshopper2.Framework.Plugin") is null)
            return [];

        Registrations registrations = new(host, sdk);
        IFieldSymbol? noBake = host.Member("F:Grasshopper2.Bake.BakeDataState.None") as IFieldSymbol;
        return [
            new AnalyzerAction.CompilationEnd(registrations),
            new AnalyzerAction.Symbol([SymbolKind.Method], (symbol, _) => symbol is IMethodSymbol method && FindAttribute(method, sdk.Merit) is { } merit
                && registrations.SignatureFault(method, merit) is { } fault
                ? [Registrations.Rejected(method, fault, "never adds it as a conversion")]
                : []),
            Types(host, sdk),
            Rule(host.Members(
                "O:Grasshopper2.Components.InputAdder.AddEnum", "O:Grasshopper2.Components.ModularInputAdder.AddEnum",
                "O:Grasshopper2.Components.ModularInputAdder.AddHiddenEnum", "O:Grasshopper2.Parameters.Standard.IntegerParameter.SetEnum"),
                static (operation, _) => operation is IInvocationOperation {
                    TargetMethod.TypeArguments: [INamedTypeSymbol { EnumUnderlyingType.SpecialType: not SpecialType.System_Int32 } enumeration],
                } ? (operation, $"uses `{enumeration.Name}` with a non-`int` backing type", "cannot use the value as a 32-bit integer preset") : null),
            Rule(host.Members("O:Grasshopper2.Bake.BakeContext.FindBakedObjects"), (operation, _) => operation is IInvocationOperation call
                && Argument(call, 1) is { } states && SkipConversions(states) is IBinaryOperation { OperatorKind: BinaryOperatorKind.Or, ConstantValue.Value: int mask } flags
                && noBake is { ConstantValue: int empty } && mask != empty
                && TraverseBreadthFirst<IOperation>(
                        [flags],
                        static part => SkipConversions(part) is IBinaryOperation { OperatorKind: BinaryOperatorKind.Or, LeftOperand: var left, RightOperand: var right } ? [left, right] : [])
                    .Any(part => IsSame(TargetSymbol(SkipConversions(part)), noBake))
                    ? (states, "combines `BakeDataState.None` with another state", "excludes objects without a bake key")
                    : null),
            Rule(host.Members("O:Grasshopper2.Types.Conversion.ConversionRepository.CustomError"), static (operation, _)
                => operation is IInvocationOperation call && Argument(call, 2) is { ConstantValue: { HasValue: true, Value: var text } } format
                ? text switch {
                    null => (format, "receives an invalid format argument", "throws `ArgumentNullException`"),
                    string pattern when IsMalformed(pattern) => (format, "receives an invalid format argument", "throws `FormatException`"),
                    _ => null,
                }
                : null),
            Settings(host, sdk),
            Rule(host.Members("F:Grasshopper2.Settings.SandBoxChanged"), static (operation, _) => operation is IFieldReferenceOperation field && IsWriteOnly(field)
                ? (field, "is assigned in place of `+=` or `-=`", "drops every other handler")
                : null),
            Addition(host, sdk),
            Naming(host),
            SupersededStart(host, sdk),
            Replay(host),
            Requirements(host),
            Validation(host, sdk),
            Metadata(host),
            Loading(host),
        ];
    }

    private static AnalyzerAction.MemberReference Rule(
        ImmutableArray<ISymbol> members, Func<IOperation, OperationAnalysisContext, (IOperation Site, string Fault, string Consequence)?> check)
        => new(members, (operation, analysis) => TargetSymbol(operation) is { } member && check(operation, analysis) is var (site, fault, consequence)
            ? [Diagnostic.Create(Descriptors.RejectedDeclaration, site.Syntax.GetLocation(), DisplayName(member), fault, consequence)]
            : []);

    private static AnalyzerAction.Symbol Types(CompilationStart host, GrasshopperSymbols sdk) {
        INamedTypeSymbol? plugin = host.Type("T:Grasshopper2.Framework.Plugin");
        INamedTypeSymbol? contract = host.Type("T:Grasshopper2.Types.Assistant.ITypeAssistant");
        INamedTypeSymbol? assistant = host.Type("T:Grasshopper2.Types.Assistant.TypeAssistant`1");
        bool missingId = host.PlugInRole is not RhinoPlugInRole.Entry && host.Table(static start => new RhinoCommonSymbols(start)).AssemblyId is null;
        ImmutableArray<(IMethodSymbol First, IMethodSymbol Second, IPropertySymbol Support, bool IsStorage, string Consequence)> pairs = [
            .. from row in new[] {
                   (First: "Format", Second: "Parse", Support: "ZupportsRoundTripping", IsStorage: false, Consequence: "treats the type as having no text form"),
                   (First: "Write", Second: "Read", Support: "ZupportsReadWrite", IsStorage: true, Consequence: "treats the type as unable to be stored"),
               }
               from first in GetMethods(assistant, row.First).Where(static method => method.IsVirtual).Take(1)
               from second in GetMethods(assistant, row.Second).Where(static method => method.IsVirtual).Take(1)
               from support in contract?.GetMembers(row.Support).OfType<IPropertySymbol>() ?? []
               select (first, second, support, row.IsStorage, row.Consequence),
        ];

        return new AnalyzerAction.Symbol([SymbolKind.NamedType], (symbol, _) => symbol switch {
            not INamedTypeSymbol { TypeKind: TypeKind.Class, IsAbstract: false } => [],
            INamedTypeSymbol type when plugin is not null && missingId && InheritsFrom(type, plugin) && RhinoCommonSymbols.IsDiscovered(type)
                => [Registrations.Rejected(type, "is declared in an assembly without a `Guid` attribute", "refuses to load the plug-in")],
            INamedTypeSymbol type when !type.AllInterfaces.Any(implemented => IsSame(implemented, contract)) => [],
            INamedTypeSymbol type when BaseTypesAndSelf(type).OfType<INamedTypeSymbol>().FirstOrDefault(ancestor => IsSame(ancestor, assistant)) is { TypeArguments: [var assisted] }
                => from pair in pairs
                   where !(pair.IsStorage && sdk.IsStorable(assisted)) && IsSame(type.FindImplementationForInterfaceMember(pair.Support)?.ContainingType, assistant)
                   let first = MemberDispatch.Implementation(type, pair.First) is { IsOverride: true }
                   where first != (MemberDispatch.Implementation(type, pair.Second) is { IsOverride: true })
                   let half = first ? (Present: pair.First, Missing: pair.Second) : (Present: pair.Second, Missing: pair.First)
                   select Registrations.Rejected(type, $"overrides `{half.Present.Name}` without `{half.Missing.Name}`", pair.Consequence),
            INamedTypeSymbol type when assistant is not null && RhinoCommonSymbols.IsDiscovered(type) => [
                Registrations.Rejected(type, "implements `ITypeAssistant` without deriving `TypeAssistant<T>`", "cannot return it from `TypeAssistantServer.FindConstructor<T>`"),
            ],
            _ => [],
        });
    }

    private static AnalyzerAction.MemberReference Settings(CompilationStart host, GrasshopperSymbols sdk) {
        ImmutableArray<ISymbol> titles = host.Members("P:Grasshopper2.Settings.Setting.Nomen");
        ImmutableArray<ISymbol> types = host.Members($"T:{typeof(Guid).FullName}", $"T:{typeof(TimeSpan).FullName}",
            "T:Eto.Drawing.Color", "T:Eto.Drawing.SizeF", "T:Eto.Drawing.PointF", "T:Eto.Drawing.RectangleF");
        return Rule([.. sdk.Setting?.InstanceConstructors ?? []], (operation, _) => operation switch {
            IObjectCreationOperation creation when Argument(creation, 0) is { ConstantValue: { HasValue: true, Value: var text } } name && string.IsNullOrWhiteSpace(text as string)
                => (name, "has an empty setting name", "throws `ArgumentNullException` during construction"),
            IObjectCreationOperation creation when Argument(creation, 1) is { } file && IsNullConstant(SkipConversions(file))
                => (file, "has no settings file", "throws `ArgumentNullException` during construction"),
            IObjectCreationOperation { Type: INamedTypeSymbol { TypeArguments: [var type] } }
                when type.TypeKind is not (TypeKind.Enum or TypeKind.TypeParameter or TypeKind.Error)
                    && type.SpecialType is not (SpecialType.System_String or SpecialType.System_Boolean or SpecialType.System_Int32 or SpecialType.System_Single
                        or SpecialType.System_Double or SpecialType.System_DateTime) && !IsOneOf(type, types) && !sdk.IsStorable(type)
                => (operation, $"holds `{type.Name}`, which `Setting<T>` cannot read", "throws `NotSupportedException` during construction"),
            IObjectCreationOperation { Initializer.Initializers: var initializers }
                when initializers.OfType<ISimpleAssignmentOperation>().Any(assignment => IsOneOf(TargetSymbol(assignment.Target), titles) && !IsNullConstant(SkipConversions(assignment.Value)))
                    && ExplicitParent(operation) switch {
                        IFieldInitializerOperation { InitializedFields: [var field, ..] } => field,
                        IPropertyInitializerOperation { InitializedProperties: [var property, ..] } => property,
                        ISimpleAssignmentOperation { Target: IFieldReferenceOperation { Field: var field } } => field,
                        _ => (ISymbol?)null,
                    } is { } owner && (!owner.IsStatic || owner.ContainingType.IsGenericType)
                => (operation, $"is held by `{DisplayName(owner)}`, where the static fields of non-generic types alone are read", "never lists it in Preferences"),
            _ => null,
        });
    }

    private static AnalyzerAction.MemberReference Addition(CompilationStart host, GrasshopperSymbols sdk) {
        ImmutableArray<ISymbol> additions = host.Members([
            .. from direction in s_directions
               from id in new[] { $"{direction}Adder.Add", $"Modular{direction}Adder.Add", $"Modular{direction}Adder.AddHidden", $"ComponentParameters.Add{direction}" }
               select $"O:Grasshopper2.Components.{id}",
        ]);
        ImmutableArray<ISymbol> removals = host.Members([.. s_directions.Select(static direction => $"O:Grasshopper2.Components.ComponentParameters.Remove{direction}")]);
        ImmutableArray<(ImmutableArray<ISymbol> Add, ImmutableArray<ISymbol> Remove)> sides = [
            .. s_directions.Select(direction => (host.Members($"O:Grasshopper2.Components.ComponentParameters.Add{direction}"),
                host.Members($"O:Grasshopper2.Components.ComponentParameters.Remove{direction}"))),
        ];

        ImmutableArray<ISymbol> owners = host.Members("P:Grasshopper2.Components.Component.Parameters");

        bool Attached(ImmutableArray<IOperation> candidates, IOperation use, DataFlow flow)
            => flow.Before(use, step => candidates.Contains(step) || (step is IInvocationOperation removal && IsOneOf(removal.TargetMethod, removals)
                && candidates.Any(prior => sides.Any(side => IsOneOf(TargetSymbol(prior), side.Add) && IsOneOf(removal.TargetMethod, side.Remove))
                    && flow.SameOrigin(CallGraph.Instance(prior), removal.Instance, property => IsOneOf(property, owners))
                    && (Argument(removal, 0)?.Type?.SpecialType is SpecialType.System_Int32
                        || flow.SameOrigin(Parameter(prior), Parameter(removal), static _ => false)))))
                is ( { IsEmpty: false } nearest, false) && nearest.All(candidates.Contains);

        return Rule(additions, (operation, analysis) => Parameter(operation) switch {
            { } parameter when IsNullConstant(SkipConversions(parameter)) => (parameter, "receives a null parameter", "throws `ArgumentNullException`"),
            { } parameter when host.Flow(analysis) is var flow
                && flow.ReachingDefinitions(parameter) is [not (IPropertyReferenceOperation or IInvocationOperation)]
                && flow.Before(operation, earlier => earlier.Syntax != operation.Syntax && IsOneOf(TargetSymbol(earlier), additions) && Parameter(earlier) is { } prior
                    && flow.SameOrigin(parameter, prior, static _ => false)) is ( { IsEmpty: false } nearest, false)
                && Attached(nearest, operation, flow)
                => (parameter, "receives a parameter an earlier call already added", "throws `ArgumentException`"),
            _ => null,
        });

        IOperation? Parameter(IOperation operation)
            => operation is IInvocationOperation call && (IsOneOf(call.TargetMethod, additions) || IsOneOf(call.TargetMethod, removals))
                ? call.Arguments.FirstOrDefault(argument => IsSame(argument.Parameter?.Type, sdk.Parameter))?.Value
                : null;
    }

    private static AnalyzerAction.MemberReference Naming(CompilationStart host) {
        ImmutableArray<ISymbol> names = host.Members("P:Grasshopper2.Doc.IDocumentObject.UserName", "P:Grasshopper2.Doc.DocumentObject.UserName");
        ImmutableArray<ISymbol> maintenance = host.Members("O:Grasshopper2.Components.Component.VariableParameterMaintenance");
        ImmutableArray<ISymbol> parameters = host.Members([
            .. s_directions.Select(static direction => $"O:Grasshopper2.Components.ComponentParameters.{direction}"),
            .. s_directions.Select(static direction => $"P:Grasshopper2.Components.ComponentParameters.{direction}s"),
        ]);
        return Rule(names, (operation, analysis) => operation is IPropertyReferenceOperation { Instance: { } owner, Parent: ISimpleAssignmentOperation { Target: var target, Value: var value } }
            && target == operation && IsGeneratedText(value) && OverriddenMembersAndSelf(analysis.ContainingSymbol).Any(member => IsOneOf(member, maintenance))
            && host.Flow(analysis) is var flow
            && flow.ReachingDefinitions(owner, RhinoCommonSymbols.SourceCollection) is { IsEmpty: false } origins
            && origins.All(origin => IsOneOf(TargetSymbol(origin), parameters))
            && !flow.Guarded(operation, (condition, _) => condition.DescendantsAndSelf().OfType<IPropertyReferenceOperation>()
                .Any(read => IsOneOf(read.Property, names) && flow.SameOrigin(owner, read.Instance, static _ => false)))
                ? (operation, "is assigned a generated name", "replaces the name the user typed on every load, assign `FallbackName`")
                : null);

        static bool IsGeneratedText(IOperation value)
            => value.ConstantValue is { HasValue: true, Value: var text }
                ? text is string { Length: > 0 }
                : SkipConversions(value) is IInterpolatedStringOperation interpolation
                    && interpolation.Descendants().All(static part => part.Type?.SpecialType is not SpecialType.System_String || part.ConstantValue.HasValue);
    }

    private static AnalyzerAction.MemberReference SupersededStart(CompilationStart host, GrasshopperSymbols sdk) {
        ImmutableArray<ISymbol> servers = host.Members("P:Grasshopper2.Doc.Document.Solution");
        return Rule([.. sdk.Starts, .. sdk.Waits], (operation, analysis) => operation is IInvocationOperation { Instance: { } server }
            && host.Flow(analysis) is var flow
            && flow.Before(operation, static earlier => earlier is IInvocationOperation or IAwaitOperation) is ( { IsEmpty: false } nearest, false)
            && nearest.All(earlier => earlier is IInvocationOperation { Instance: { } prior } call && IsOneOf(call.TargetMethod, sdk.Starts)
                && IsResultDiscarded(call) && flow.SameOrigin(server, prior, property => IsOneOf(property, servers)))
                ? (operation, "immediately follows an unobserved start on the same server", "can cancel that solution or reuse its component results under a new solution ID")
                : null);
    }

    private static AnalyzerAction.MemberReference Replay(CompilationStart host) {
        ImmutableArray<ISymbol> undo = host.Members("M:Grasshopper2.Undo.History.Undo(Grasshopper2.Undo.Node)");
        ImmutableArray<ISymbol> redo = host.Members("M:Grasshopper2.Undo.History.Redo(Grasshopper2.Undo.Node)");
        ImmutableArray<ISymbol> firstUndo = host.Members("P:Grasshopper2.Undo.History.FirstUndo");
        ImmutableArray<ISymbol> firstRedo = host.Members("P:Grasshopper2.Undo.History.FirstRedo");
        ImmutableArray<ISymbol> histories = host.Members("P:Grasshopper2.Doc.Document.Undo");
        return Rule([.. undo, .. redo], (operation, analysis) => operation is IInvocationOperation { Instance: { } history } call
            && Argument(call, 0) is { } argument
            && (IsOneOf(call.TargetMethod, undo) ? firstRedo : firstUndo) is var opposite
            && host.Flow(analysis) is var flow
            && flow.ReachingDefinitions(argument) is { IsEmpty: false } origins
            && origins.All(origin => origin is IPropertyReferenceOperation { Property: var cursor, Instance: { } owner }
                && IsOneOf(cursor, opposite) && flow.SameOrigin(history, owner, property => IsOneOf(property, histories)))
            && origins.All(origin => ContainingBody(origin) == ContainingBody(call))
            && flow.Before(call, step => origins.Contains(step) || step is IInvocationOperation or IAwaitOperation
                or ISimpleAssignmentOperation { Target: IMemberReferenceOperation }
                || (step is IPropertyReferenceOperation read && IsOneOf(read.Property, IsOneOf(call.TargetMethod, undo) ? firstUndo : firstRedo)))
                is ( { IsEmpty: false } nearest, false) && nearest.All(origins.Contains)
            && origins[0] is IPropertyReferenceOperation { Property: var target }
                ? (argument, $"targets the opposite cursor `{target.Name}`", "cannot move the undo history in that direction")
                : null);
    }

    private static AnalyzerAction.MemberReference Requirements(CompilationStart host) {
        ImmutableArray<ISymbol> restorable = host.Members("P:Grasshopper2.Framework.PluginRequirements.Restorable");
        ImmutableArray<ISymbol> sequenceOwners = host.Members($"T:{typeof(Enumerable).FullName}", $"T:{typeof(Array).FullName}");
        return Rule(host.Members("P:Grasshopper2.Framework.PluginRequirement.Core"), (operation, analysis) => {
            if (operation is not IPropertyReferenceOperation { Instance: { } requirement }) return null;
            DataFlow flow = host.Flow(analysis);
            bool FromRestorable(IOperation items)
                => flow.ReachingDefinitions(items) is { IsEmpty: false } sources && sources.All(source => IsOneOf(TargetSymbol(source), restorable));

            return flow.ReachingDefinitions(requirement) is { IsEmpty: false } origins
                && origins.All(origin => origin switch {
                    _ when RhinoCommonSymbols.SourceCollection(origin) is { } items => FromRestorable(items),
                    IParameterReferenceOperation { Parameter: { Ordinal: 0, ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.AnonymousFunction } } parameter }
                        when FirstAncestor<IAnonymousFunctionOperation>(origin, function => IsSame(function.Symbol, parameter.ContainingSymbol)) is {
                            Symbol.Parameters: [_] or [_, { Type.SpecialType: SpecialType.System_Int32 }],
                        } lambda
                            && ExplicitParent(lambda) is IDelegateCreationOperation { Parent: IArgumentOperation { Parent: IInvocationOperation call } }
                            && IsOneOf(call.TargetMethod.ContainingType, sequenceOwners) && Receiver(call) is { } items => FromRestorable(items),
                    _ => false,
                })
                ? (operation, "checks a requirement from `Restorable`", "has already excluded missing core plug-ins, inspect `Missing` for those")
                : null;
        });
    }

    private static AnalyzerAction.MemberReference Validation(CompilationStart host, GrasshopperSymbols sdk) {
        INamedTypeSymbol? mode = host.Type("T:Grasshopper2.Doc.SolutionMode");
        ImmutableArray<ISymbol> taskResults = host.Members("P:System.Threading.Tasks.Task`1.Result", "O:System.Threading.Tasks.Task`1.ConfigureAwait");
        ImmutableArray<object> unvalidatedModes = [
            .. host.Members("F:Grasshopper2.Doc.SolutionMode.Regular", "F:Grasshopper2.Doc.SolutionMode.Headless")
                .OfType<IFieldSymbol>().Select(static field => field.ConstantValue).OfType<object>(),
        ];
        return Rule(
            host.Members("M:Grasshopper2.Doc.Solution.IsParameterHashValid(Grasshopper2.Parameters.IParameter)", "P:Grasshopper2.Doc.Solution.InvalidParameters"),
            (operation, analysis) => CallGraph.Instance(operation) is { } solution
                && host.Flow(analysis).ReachingDefinitions(solution, step => step switch {
                    IAwaitOperation { Operation: var awaited } => awaited,
                    _ when IsOneOf(TargetSymbol(step), taskResults) => CallGraph.Instance(step),
                    _ => null,
                }) is { IsEmpty: false } origins
                && origins.All(origin => origin switch {
                    IInvocationOperation call when IsOneOf(call.TargetMethod, sdk.Waits) || IsOneOf(call.TargetMethod, sdk.Starts)
                        => call.TargetMethod.Parameters.IsEmpty || SkipsValidation(call.Arguments),
                    IObjectCreationOperation { Arguments: var arguments } => SkipsValidation(arguments),
                    _ => false,
                })
                    ? (operation, "reads a solution started without validation", "has no validation results to return")
                    : null);

        bool SkipsValidation(ImmutableArray<IArgumentOperation> arguments)
            => arguments.Any(argument => IsSame(argument.Parameter?.Type, mode) && argument.Value.ConstantValue.Value is { } value && unvalidatedModes.Contains(value));
    }

    private static AnalyzerAction.MemberReference Metadata(CompilationStart host) {
        INamedTypeSymbol? name = host.Type("T:Grasshopper2.Data.Meta.MetaName");
        INamedTypeSymbol? bigInteger = host.Type(typeof(System.Numerics.BigInteger));
        ImmutableArray<ISymbol> integerAdds = host.Members("M:Grasshopper2.Data.Meta.MetaData.Add(Grasshopper2.Data.Meta.MetaName,System.Int32)");
        return Rule(
            host.Members("O:Grasshopper2.Data.Meta.MetaData.Get", "O:Grasshopper2.Data.Meta.MetaDataExtensions.TryGet"),
            (operation, analysis) => operation is IInvocationOperation { TargetMethod.TypeArguments: [var type] } call && IsSame(type, bigInteger) && Receiver(call) is { } metadata
                && call.Arguments.Where(argument => IsSame(argument.Parameter?.Type, name)).OrderBy(static argument => argument.Parameter?.Ordinal).FirstOrDefault() is { Value: var key }
                && host.Flow(analysis) is var flow
                && flow.ReachingDefinitions(metadata) is [IInvocationOperation add] && IsOneOf(add.TargetMethod, integerAdds)
                && Argument(add, 0) is { } addedKey && flow.SameOrigin(addedKey, key, static _ => true)
                    ? (operation, "requests `BigInteger` from an `int` entry", "throws while unboxing instead of widening the integer")
                    : null);
    }

    private static AnalyzerAction.MemberReference Loading(CompilationStart host) {
        ImmutableArray<ISymbol> headlessTests = host.Members("P:Rhino.RhinoApp.IsRunningHeadless", "P:Rhino.RhinoApp.IsRunningBatchMode", "P:Rhino.RhinoApp.IsRunningUnattended");
        IMethodSymbol? constructor = host.Member("M:Grasshopper2.Doc.DocumentIO.#ctor(Grasshopper2.Doc.Document,System.Boolean,System.Boolean,System.Boolean,System.Boolean)") as IMethodSymbol;
        IParameterSymbol? resolvePlugins = constructor?.Parameters.FirstOrDefault(static parameter => parameter.Name is "resolvePlugins");
        return Rule(
            host.Members("M:Grasshopper2.Doc.DocumentIO.Open(System.String,System.Collections.Generic.IEnumerable{Grasshopper2.Doc.Document},System.Action{Grasshopper2.Doc.Document})"),
            (operation, analysis) => operation is IInvocationOperation { Instance: { } source }
                && host.Flow(analysis) is var flow
                && flow.ReachingDefinitions(source) is [IObjectCreationOperation { Arguments: var arguments }]
                && arguments.Any(argument => IsSame(argument.Parameter, resolvePlugins) && argument.Value.ConstantValue.Value is true)
                && flow.Guarded(operation, (condition, outcome) => outcome && IsOneOf(TargetSymbol(SkipConversions(condition)), headlessTests))
                    ? (operation, "opens a file with plug-in resolution enabled on a headless path", "can open a missing plug-in dialog")
                    : null);
    }

    private static bool IsMalformed(string format) {
        try {
            _ = string.Format(System.Globalization.CultureInfo.InvariantCulture, format, "", "");
            return false;
        } catch (FormatException) {
            return true;
        }
    }
}
