using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.Grasshopper;

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class Conversions(CompilationStart host, GrasshopperSymbols sdk) : RegistrationAnalyzer(OperationKind.MethodReference) {
    private readonly INamedTypeSymbol? _repository = host.Type("T:Grasshopper2.Types.Conversion.ConversionRepository");

    private readonly INamedTypeSymbol? _methodInfo = host.Type(typeof(System.Reflection.MethodInfo));

    private readonly ImmutableArray<ISymbol> _lookups = host.Members($"O:{typeof(Type).FullName}.{nameof(Type.GetMethod)}");

    private readonly ImmutableArray<ISymbol> _delegateMethods = host.Members($"P:{typeof(Delegate).FullName}.{nameof(Delegate.Method)}");

    // --- [SIGNATURES]

    internal static Diagnostic Rejected(ISymbol declaration, string fault, string consequence)
        => Diagnostic.Create(Descriptors.RejectedDeclaration, declaration.Locations[0], declaration.Name, fault, consequence);

    internal static bool IsDiscovered(INamedTypeSymbol type)
        => type is { IsAbstract: false, IsGenericType: false } && IsPublic(type)
        && type.InstanceConstructors.Any(static constructor => constructor is { Parameters.IsEmpty: true, DeclaredAccessibility: Accessibility.Public });

    internal string? SignatureFault(IMethodSymbol method)
        => FindAttribute(method, sdk.Merit) is { } merit ? method switch {
            { ReturnsVoid: false } => "returns a value",
            { IsGenericMethod: true } => "is a generic method",
            { IsStatic: false } => "requires an instance to bind its open delegate",
            { Parameters: not [{ RefKind: RefKind.None }, { RefKind: RefKind.Out }] } => "takes other than one input and one `out` result",
            { Parameters: [var input, var output] } when SymbolEqualityComparer.Default.Equals(input.Type, output.Type) => "converts a type to itself",
            _ when method.Parameters.Any(static parameter => parameter.Type is { IsRefLikeType: true } or { TypeKind: TypeKind.Pointer or TypeKind.FunctionPointer })
                => "takes a type the conversion delegate cannot use as a generic argument",
            _ when merit.ConstructorArguments is [{ Value: var value }] && sdk.Zilch.Any(zilch => Equals(zilch.ConstantValue, value)) => "has merit `Zilch`",
            _ => null,
        } : null;

    // --- [REGISTRATIONS]

    internal (IOperation Site, string Fault, string Consequence)? RegistrationFault(IOperation operation, OperationAnalysisContext analysis)
        => operation is IInvocationOperation { Arguments: [{ Value: var value, Parameter.Type: var type }] }
            ? (IsNullConstant(SkipConversions(value)), IsSame(type, _methodInfo)) switch {
                (true, true) => (value, "receives null", "throws `ArgumentNullException`"),
                (true, false) => (value, "receives null", "refuses to register it"),
                (false, true) when host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && MethodOrigins(value, flow).Select(origin => origin switch {
                        IInvocationOperation { Instance: { } owner } lookup when IsOneOf(lookup.TargetMethod, _lookups) && flow.ReachingDefinitions(owner).Any(sdk.IsOpenType)
                            => "receives a method on an open generic type",
                        IMethodReferenceOperation { Method: var method } when FindAttribute(method, sdk.Merit) is null => "has no `Merit` attribute",
                        IMethodReferenceOperation { Method: var method } when SignatureFault(method.OriginalDefinition) is null => SignatureFault(method),
                        _ => null,
                    }).FirstOrDefault(static fault => fault is not null) is { } fault => (value, fault, "never adds it as a conversion"),
                _ => null,
            }
            : null;

    protected override IEnumerable<RegistrationFact> Registrations(IInvocationOperation call, OperationAnalysisContext analysis)
        => IsOneOf(call.TargetMethod, sdk.Registrations) && call.Arguments is [{ Value: var value, Parameter.Type: var type }] && IsSame(type, _methodInfo)
            && !IsNullConstant(SkipConversions(value)) && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
            ? from origin in MethodOrigins(value, flow)
              from fact in LookupMembers(origin, flow).Select(static RegistrationFact (member) => new RegistrationFact.Member(member)).DefaultIfEmpty(Registration(origin))
              select fact
            : [];

    protected override IEnumerable<Diagnostic> Find(ImmutableArray<RegistrationFact> facts, Func<ISymbol, bool> isRegistered, CompilationAnalysisContext end) {
        ImmutableArray<IMethodSymbol> conversions = RepositoryMethods(CallGraph.Types(end.Compilation.Assembly.GlobalNamespace));
        ImmutableArray<IMethodSymbol> discovered = [
            .. conversions.Where(static method => method.DeclaredAccessibility is Accessibility.Public && IsDiscovered(method.ContainingType)),
        ];
        ImmutableArray<IMethodSymbol> standard = [
            .. RepositoryMethods(host.Type("T:Grasshopper2.Types.ConversionMethods.StringConversions")?.ContainingNamespace.GetTypeMembers() ?? [])
                .Where(static method => method.DeclaredAccessibility is Accessibility.Public),
        ];
        return [
            .. from method in conversions
               where method.ContainingType.IsGenericType && IsPublic(method) && !isRegistered(method)
               select Rejected(method, "belongs to an open conversion repository", "cannot discover it without a closed delegate"),
            .. from method in discovered
               where HasPairOf(standard, method)
               select Rejected(method, "converts a pair Grasshopper already converts", "keeps its own conversion"),
            .. from method in discovered
               where !HasPairOf(standard, method) && HasPairOf(discovered, method)
               select Rejected(method, "converts a pair another method converts", "keeps whichever it discovers first"),
        ];
    }

    private static bool HasPairOf(ImmutableArray<IMethodSymbol> methods, IMethodSymbol method)
        => methods.Any(other => !SymbolEqualityComparer.Default.Equals(other, method)
            && other.Parameters.Zip(method.Parameters, static (left, right) => SymbolEqualityComparer.Default.Equals(left.Type, right.Type)).All(static isSame => isSame));

    private ImmutableArray<IMethodSymbol> RepositoryMethods(IEnumerable<INamedTypeSymbol> types)
        => _repository is null ? [] : [
            .. from type in types
               where !type.IsAbstract && InheritsFrom(type, _repository)
               from method in type.GetMembers().OfType<IMethodSymbol>()
               where FindAttribute(method, sdk.Merit) is not null && SignatureFault(method) is null
               select method,
        ];

    private ImmutableArray<IOperation> MethodOrigins(IOperation value, DataFlow flow)
        => flow.ReachingDefinitions(value, step => step is IPropertyReferenceOperation { Property: var property, Instance: var function } && IsOneOf(property, _delegateMethods) ? function : null);

    private IEnumerable<ISymbol> LookupMembers(IOperation origin, DataFlow flow)
        => origin is IInvocationOperation { Instance: { } owner } lookup && IsOneOf(lookup.TargetMethod, _lookups)
            && Argument(lookup, 0) is { ConstantValue: { HasValue: true, Value: string name } }
            ? from definition in flow.ReachingDefinitions(owner).OfType<ITypeOfOperation>()
              where definition.TypeOperand is INamedTypeSymbol { IsUnboundGenericType: false }
              from member in definition.TypeOperand.GetMembers(name)
              select member
            : [];
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class RejectedDeclarationRule() : CompilationStartAnalyzer(Descriptors.RejectedDeclaration) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        GrasshopperSymbols sdk = host.Table(static host => new GrasshopperSymbols(host));
        if (sdk.Merit is null && sdk.Setting is null && sdk.Parameter is null && sdk.DocumentObject is null && host.Type("T:Grasshopper2.Framework.Plugin") is null)
            return [];

        Conversions conversions = new(host, sdk);
        IFieldSymbol? noBake = host.Members("F:Grasshopper2.Bake.BakeDataState.None").OfType<IFieldSymbol>().SingleOrDefault();
        return [
            .. sdk.Merit is null ? [] : new AnalyzerAction[] {
                new AnalyzerAction.CompilationEnd(() => conversions),
                new AnalyzerAction.Symbol([SymbolKind.Method], (symbol, _) => symbol is IMethodSymbol method && conversions.SignatureFault(method) is { } fault
                    ? [Conversions.Rejected(method, fault, "never adds it as a conversion")]
                    : []),
            },
            Types(host, sdk),
            Rule(sdk.Registrations, conversions.RegistrationFault),
            Rule(sdk.Registrations, static (operation, _) => operation is IInvocationOperation call && IsResultDiscarded(call)
                && !(call.Arguments is [{ Value: var value }] && IsNullConstant(SkipConversions(value)))
                    ? (call, "discards the registration result", "can reject registration without the caller seeing the failure")
                    : null),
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
            Rule(sdk.CustomErrors, static (operation, _) => operation is IInvocationOperation call && Argument(call, 2) is { ConstantValue: { HasValue: true, Value: var text } } format
                ? text switch {
                    null => (format, "receives an invalid format argument", "throws `ArgumentNullException`"),
                    string pattern when IsMalformed(pattern) => (format, "receives an invalid format argument", "throws `FormatException`"),
                    _ => null,
                }
                : null),
            Settings(host, sdk),
            Rule(sdk.SandBoxEvents, static (operation, _) => operation is IFieldReferenceOperation field && IsWriteOnly(field)
                ? (field, "is assigned in place of `+=` or `-=`", "drops every other handler")
                : null),
            Addition(host, sdk),
            Naming(host),
            SupersededStart(host, sdk),
            Replay(host),
            Requirements(host),
            Validation(host),
            Metadata(host),
            Loading(host),
        ];
    }

    private static AnalyzerAction.MemberReference Rule(
        ImmutableArray<ISymbol> members, Func<IOperation, OperationAnalysisContext, (IOperation Site, string Fault, string Consequence)?> check)
        => new(members, (operation, analysis) => TargetSymbol(operation) is { } member && check(operation, analysis) is var (site, fault, consequence)
            ? [Diagnostic.Create(Descriptors.RejectedDeclaration, site.Syntax.GetLocation(), DisplayName(member), fault, consequence)]
            : []);

    // --- [TYPES]

    private static AnalyzerAction.Symbol Types(CompilationStart host, GrasshopperSymbols sdk) {
        INamedTypeSymbol? plugin = host.Type("T:Grasshopper2.Framework.Plugin");
        INamedTypeSymbol? contract = host.Type("T:Grasshopper2.Types.Assistant.ITypeAssistant");
        INamedTypeSymbol? assistant = host.Type("T:Grasshopper2.Types.Assistant.TypeAssistant`1");
        INamedTypeSymbol? identity = host.Type(typeof(System.Runtime.InteropServices.GuidAttribute));
        bool hasAssemblyId = host.Compilation.Assembly.GetAttributes().Any(attribute => IsSame(attribute.AttributeClass, identity)
            && attribute.ConstructorArguments is [{ Value: string text }] && Guid.TryParse(text, out Guid id) && id != Guid.Empty);
        ImmutableArray<(ISymbol First, ISymbol Second, ISymbol Support, bool IsStorage, string Consequence)> pairs = [
            .. from row in new[] {
                   (First: "Format", Second: "Parse", Support: "ZupportsRoundTripping", IsStorage: false, Consequence: "treats the type as having no text form"),
                   (First: "Write", Second: "Read", Support: "ZupportsReadWrite", IsStorage: true, Consequence: "treats the type as unable to be stored"),
               }
               from first in host.Members($"O:Grasshopper2.Types.Assistant.TypeAssistant`1.{row.First}").OfType<IMethodSymbol>().Where(static method => method.IsVirtual).Take(1)
               from second in host.Members($"O:Grasshopper2.Types.Assistant.TypeAssistant`1.{row.Second}").OfType<IMethodSymbol>().Where(static method => method.IsVirtual).Take(1)
               from support in host.Members($"P:Grasshopper2.Types.Assistant.ITypeAssistant.{row.Support}")
               select (first, second, support, row.IsStorage, row.Consequence),
        ];

        return new AnalyzerAction.Symbol([SymbolKind.NamedType], (symbol, _) => symbol switch {
            not INamedTypeSymbol { TypeKind: TypeKind.Class, IsAbstract: false } => [],
            INamedTypeSymbol type when plugin is not null && !hasAssemblyId && InheritsFrom(type, plugin) && Conversions.IsDiscovered(type)
                => [Conversions.Rejected(type, "is declared in an assembly without a `Guid` attribute", "refuses to load the plug-in")],
            INamedTypeSymbol type when !type.AllInterfaces.Any(implemented => IsSame(implemented, contract)) => [],
            INamedTypeSymbol type when BaseTypesAndSelf(type).OfType<INamedTypeSymbol>().FirstOrDefault(ancestor => IsSame(ancestor, assistant)) is { TypeArguments: [var assisted] }
                => from pair in pairs
                   where !(pair.IsStorage && sdk.IsStorable(assisted)) && IsSame(type.FindImplementationForInterfaceMember(pair.Support)?.ContainingType, assistant)
                   from half in new[] { (Present: pair.First, Missing: pair.Second), (Present: pair.Second, Missing: pair.First) }
                   where Overrides(type, half.Present) && !Overrides(type, half.Missing)
                   select Conversions.Rejected(type, $"overrides `{half.Present.Name}` without `{half.Missing.Name}`", pair.Consequence),
            INamedTypeSymbol type when assistant is not null && Conversions.IsDiscovered(type) => [
                Conversions.Rejected(type, "implements `ITypeAssistant` without deriving `TypeAssistant<T>`", "cannot return it from `TypeAssistantServer.FindConstructor<T>`"),
            ],
            _ => [],
        });

        static bool Overrides(INamedTypeSymbol type, ISymbol member)
            => BaseTypesAndSelf(type).SelectMany(ancestor => ancestor.GetMembers(member.Name))
                .Any(declared => !IsSame(declared, member) && OverriddenMembersAndSelf(declared).Any(overridden => IsSame(overridden, member)));
    }

    // --- [MEMBERS]

    private static AnalyzerAction.MemberReference Settings(CompilationStart host, GrasshopperSymbols sdk) {
        ImmutableArray<ISymbol> titles = host.Members("P:Grasshopper2.Settings.Setting.Nomen");
        return Rule([.. sdk.Setting?.InstanceConstructors ?? []], (operation, _) => operation switch {
            IObjectCreationOperation creation when ArgumentValue(creation, 0) is { ConstantValue: { HasValue: true, Value: var text } } name && string.IsNullOrWhiteSpace(text as string)
                => (name, "has an empty setting name", "throws `ArgumentNullException` during construction"),
            IObjectCreationOperation creation when ArgumentValue(creation, 1) is { } file && IsNullConstant(SkipConversions(file))
                => (file, "has no settings file", "throws `ArgumentNullException` during construction"),
            IObjectCreationOperation { Type: INamedTypeSymbol { TypeArguments: [var type] } }
                when type.TypeKind is not (TypeKind.Enum or TypeKind.TypeParameter or TypeKind.Error) && !IsOneOf(type, sdk.SettingTypes) && !sdk.IsStorable(type)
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

        static IOperation? ArgumentValue(IObjectCreationOperation creation, int ordinal) => creation.Arguments.FirstOrDefault(argument => argument.Parameter?.Ordinal == ordinal)?.Value;
    }

    private static AnalyzerAction.MemberReference Addition(CompilationStart host, GrasshopperSymbols sdk) {
        ImmutableArray<ISymbol> removals = host.Members(
            "O:Grasshopper2.Components.ComponentParameters.RemoveInput", "O:Grasshopper2.Components.ComponentParameters.RemoveOutput");
        return Rule(sdk.ParameterAdders, (operation, analysis) => AddedParameter(operation) switch {
            { } parameter when IsNullConstant(SkipConversions(parameter)) => (parameter, "receives a null parameter", "throws `ArgumentNullException`"),
            { } parameter when host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                && flow.ReachingDefinitions(parameter) is [not (IPropertyReferenceOperation or IInvocationOperation)]
                && flow.Before(operation, earlier => earlier.Syntax != operation.Syntax && (IsOneOf(TargetSymbol(earlier), removals)
                    || (AddedParameter(earlier) is { } added && flow.SameOrigin(parameter, added, static _ => false)))) is ( { IsEmpty: false } nearest, false)
                && nearest.All(earlier => AddedParameter(earlier) is not null)
                => (parameter, "receives a parameter an earlier call already added", "throws `ArgumentException`"),
            _ => null,
        });

        IOperation? AddedParameter(IOperation operation)
            => operation is IInvocationOperation call && IsOneOf(call.TargetMethod, sdk.ParameterAdders)
                ? call.Arguments.FirstOrDefault(argument => IsSame(argument.Parameter?.Type, sdk.Parameter))?.Value
                : null;
    }

    private static AnalyzerAction.MemberReference Naming(CompilationStart host) {
        ImmutableArray<ISymbol> names = host.Members("P:Grasshopper2.Doc.IDocumentObject.UserName", "P:Grasshopper2.Doc.DocumentObject.UserName");
        ImmutableArray<ISymbol> maintenance = host.Members("O:Grasshopper2.Components.Component.VariableParameterMaintenance");
        ImmutableArray<ISymbol> parameters = host.Members(
            "O:Grasshopper2.Components.ComponentParameters.Input", "O:Grasshopper2.Components.ComponentParameters.Output",
            "P:Grasshopper2.Components.ComponentParameters.Inputs", "P:Grasshopper2.Components.ComponentParameters.Outputs");
        return Rule(names, (operation, analysis) => operation is IPropertyReferenceOperation { Instance: { } owner, Parent: ISimpleAssignmentOperation { Target: var target, Value: var value } }
            && target == operation && IsGeneratedText(value) && OverriddenMembersAndSelf(analysis.ContainingSymbol).Any(member => IsOneOf(member, maintenance))
            && host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
            && flow.ReachingDefinitions(owner, static step => step is IVariableDeclaratorOperation { Parent: IForEachLoopOperation { Collection: var collection } } ? collection : null)
                is { IsEmpty: false } origins
            && origins.All(origin => IsOneOf(TargetSymbol(origin), parameters))
            && !flow.Guarded(operation, (condition, _) => condition.DescendantsAndSelf().Any(part => IsOneOf(TargetSymbol(part), names)))
                ? (operation, "is assigned a generated name", "replaces the name the user typed on every load, assign `FallbackName`")
                : null);

        static bool IsGeneratedText(IOperation value)
            => value.ConstantValue is { HasValue: true, Value: var text }
                ? text is string { Length: > 0 }
                : SkipConversions(value) is IInterpolatedStringOperation interpolation
                    && interpolation.Descendants().All(static part => part.Type?.SpecialType is not SpecialType.System_String || part.ConstantValue.HasValue);
    }

    private static AnalyzerAction.MemberReference SupersededStart(CompilationStart host, GrasshopperSymbols sdk) {
        ImmutableArray<ISymbol> starts = host.Members("O:Grasshopper2.Doc.SolutionServer.Start");
        ImmutableArray<ISymbol> servers = host.Members("P:Grasshopper2.Doc.Document.Solution");
        return Rule([.. starts, .. sdk.Waits], (operation, analysis) => operation is IInvocationOperation { Instance: { } server }
            && host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
            && flow.Before(operation, static earlier => earlier is IInvocationOperation or IAwaitOperation) is ( { IsEmpty: false } nearest, false)
            && nearest.All(earlier => earlier is IInvocationOperation { Instance: { } prior } call && IsOneOf(call.TargetMethod, starts)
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
            && host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
            && flow.ReachingDefinitions(argument) is { IsEmpty: false } origins
            && origins.All(origin => origin is IPropertyReferenceOperation { Property: var cursor, Instance: { } owner }
                && IsOneOf(cursor, opposite) && flow.SameOrigin(history, owner, property => IsOneOf(property, histories)))
            && origins[0] is IPropertyReferenceOperation { Property: var target }
                ? (argument, $"targets the opposite cursor `{target.Name}`", "cannot move the undo history in that direction")
                : null);
    }

    private static AnalyzerAction.MemberReference Requirements(CompilationStart host) {
        ImmutableArray<ISymbol> restorable = host.Members("P:Grasshopper2.Framework.PluginRequirements.Restorable");
        ImmutableArray<ISymbol> sequenceOwners = host.Members($"T:{typeof(Enumerable).FullName}", $"T:{typeof(Array).FullName}");
        return Rule(host.Members("P:Grasshopper2.Framework.PluginRequirement.Core"), (operation, analysis) => {
            if (operation is not IPropertyReferenceOperation { Instance: { } requirement }) return null;
            DataFlow flow = host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken);
            bool FromRestorable(IOperation items)
                => flow.ReachingDefinitions(items) is { IsEmpty: false } sources && sources.All(source => IsOneOf(TargetSymbol(source), restorable));

            return flow.ReachingDefinitions(requirement) is { IsEmpty: false } origins
                && origins.All(origin => origin switch {
                    IArrayElementReferenceOperation { ArrayReference: var items } => FromRestorable(items),
                    IVariableDeclaratorOperation { Parent: IForEachLoopOperation { Collection: var items } } => FromRestorable(items),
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

    private static AnalyzerAction.MemberReference Validation(CompilationStart host) {
        INamedTypeSymbol? mode = host.Type("T:Grasshopper2.Doc.SolutionMode");
        ImmutableArray<ISymbol> starts = host.Members("O:Grasshopper2.Doc.SolutionServer.StartWait", "O:Grasshopper2.Doc.SolutionServer.Start");
        ImmutableArray<ISymbol> taskResults = host.Members("P:System.Threading.Tasks.Task`1.Result", "O:System.Threading.Tasks.Task`1.ConfigureAwait");
        ImmutableArray<object> unvalidatedModes = [
            .. host.Members("F:Grasshopper2.Doc.SolutionMode.Regular", "F:Grasshopper2.Doc.SolutionMode.Headless")
                .OfType<IFieldSymbol>().Select(static field => field.ConstantValue).OfType<object>(),
        ];
        return Rule(
            host.Members("M:Grasshopper2.Doc.Solution.IsParameterHashValid(Grasshopper2.Parameters.IParameter)", "P:Grasshopper2.Doc.Solution.InvalidParameters"),
            (operation, analysis) => CallGraph.Instance(operation) is { } solution
                && host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(solution, step => step switch {
                    IAwaitOperation { Operation: var awaited } => awaited,
                    _ when IsOneOf(TargetSymbol(step), taskResults) => CallGraph.Instance(step),
                    _ => null,
                }) is { IsEmpty: false } origins
                && origins.All(origin => origin switch {
                    IInvocationOperation call when IsOneOf(call.TargetMethod, starts) => call.TargetMethod.Parameters.IsEmpty || SkipsValidation(call.Arguments),
                    IObjectCreationOperation { Arguments: var arguments } => SkipsValidation(arguments),
                    _ => false,
                })
                    ? (operation, "reads a solution started without validation", "has no validation results to return")
                    : null);

        bool SkipsValidation(ImmutableArray<IArgumentOperation> arguments)
            => arguments.Any(argument => IsSame(argument.Parameter?.Type, mode) && argument.Value.ConstantValue is { HasValue: true, Value: { } value } && unvalidatedModes.Contains(value));
    }

    private static AnalyzerAction.MemberReference Metadata(CompilationStart host) {
        INamedTypeSymbol? name = host.Type("T:Grasshopper2.Data.Meta.MetaName");
        INamedTypeSymbol? bigInteger = host.Type(typeof(System.Numerics.BigInteger));
        ImmutableArray<ISymbol> integerAdds = host.Members("M:Grasshopper2.Data.Meta.MetaData.Add(Grasshopper2.Data.Meta.MetaName,System.Int32)");
        return Rule(
            host.Members(
                "M:Grasshopper2.Data.Meta.MetaData.Get``1(Grasshopper2.Data.Meta.MetaName,``0@)",
                "M:Grasshopper2.Data.Meta.MetaData.Get``1(Grasshopper2.Data.Meta.MetaName,Grasshopper2.Data.Meta.MetaName,``0@)",
                "M:Grasshopper2.Data.Meta.MetaDataExtensions.TryGet``1(Grasshopper2.Data.Meta.MetaData,Grasshopper2.Data.Meta.MetaName,``0@)",
                "M:Grasshopper2.Data.Meta.MetaDataExtensions.TryGet``1(Grasshopper2.Data.Meta.MetaData,Grasshopper2.Data.Meta.MetaName,Grasshopper2.Data.Meta.MetaName,``0@)"),
            (operation, analysis) => operation is IInvocationOperation { TargetMethod.TypeArguments: [var type] } call && IsSame(type, bigInteger) && Receiver(call) is { } metadata
                && call.Arguments.Where(argument => IsSame(argument.Parameter?.Type, name)).OrderBy(static argument => argument.Parameter?.Ordinal).FirstOrDefault() is { Value: var key }
                && host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                && flow.ReachingDefinitions(metadata) is [IInvocationOperation add] && IsOneOf(add.TargetMethod, integerAdds)
                && Argument(add, 0) is { } addedKey && flow.SameOrigin(addedKey, key, static _ => true)
                    ? (operation, "requests `BigInteger` from an `int` entry", "throws while unboxing instead of widening the integer")
                    : null);
    }

    private static AnalyzerAction.MemberReference Loading(CompilationStart host) {
        ImmutableArray<ISymbol> headlessTests = host.Members("P:Rhino.RhinoApp.IsRunningHeadless", "P:Rhino.RhinoApp.IsRunningBatchMode", "P:Rhino.RhinoApp.IsRunningUnattended");
        IParameterSymbol? resolvePlugins = host.Members("M:Grasshopper2.Doc.DocumentIO.#ctor(Grasshopper2.Doc.Document,System.Boolean,System.Boolean,System.Boolean,System.Boolean)")
            .OfType<IMethodSymbol>().SelectMany(static constructor => constructor.Parameters).SingleOrDefault(static parameter => parameter.Name is "resolvePlugins");
        return Rule(
            host.Members("M:Grasshopper2.Doc.DocumentIO.Open(System.String,System.Collections.Generic.IEnumerable{Grasshopper2.Doc.Document},System.Action{Grasshopper2.Doc.Document})"),
            (operation, analysis) => operation is IInvocationOperation { Instance: { } source }
                && host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                && flow.ReachingDefinitions(source) is [IObjectCreationOperation { Arguments: var arguments }]
                && arguments.Any(argument => IsSame(argument.Parameter, resolvePlugins) && argument.Value.ConstantValue is { HasValue: true, Value: true })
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
