using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.Grasshopper;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class RejectedDeclarationRule() : CompilationStartAnalyzer(Descriptors.RejectedDeclaration) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        GrasshopperSymbols sdk = host.Table(static held => new GrasshopperSymbols(held));
        Harvest findings = new(OperationKind.MethodReference);
        ImmutableArray<ISymbol> integerPresets = host.Members(
            "O:Grasshopper2.Components.InputAdder.AddEnum", "O:Grasshopper2.Components.ModularInputAdder.AddEnum",
            "O:Grasshopper2.Components.ModularInputAdder.AddHiddenEnum", "O:Grasshopper2.Parameters.Standard.IntegerParameter.SetEnum");
        ISymbol? noBake = host.Members("F:Grasshopper2.Bake.BakeDataState.None").SingleOrDefault();
        ImmutableArray<ISymbol> listed = host.Members("P:Grasshopper2.Settings.Setting.Nomen");
        return [
            new AnalyzerAction.CompilationEnd(() => findings),
            Conversions(host, sdk, findings),
            Types(host, sdk, findings),
            Registration(host, sdk, findings),
            .. new (ImmutableArray<ISymbol> Members, Func<IOperation, (IOperation Site, string What, string Consequence)?> Refuses)[] {
                (integerPresets, static found => found is IInvocationOperation {
                    TargetMethod.TypeArguments: [INamedTypeSymbol { EnumUnderlyingType.SpecialType: not SpecialType.System_Int32 } enumeration],
                } ? (found, $"uses `{enumeration.Name}` with a non-`int` backing type", "cannot use the value as a 32-bit integer preset") : null),
                (host.Members("O:Grasshopper2.Bake.BakeContext.FindBakedObjects"), found => found is IInvocationOperation call
                    && Argument(call, 1) is { } argument && SkipConversions(argument) is IBinaryOperation { OperatorKind: BinaryOperatorKind.Or, ConstantValue.Value: int mask } flags
                    && noBake is IFieldSymbol { ConstantValue: int empty } && mask != empty
                    && (IsSame(TargetSymbol(SkipConversions(flags.LeftOperand)), noBake) || IsSame(TargetSymbol(SkipConversions(flags.RightOperand)), noBake))
                    ? (argument, "combines `BakeDataState.None` with another state", "excludes objects without a bake key") : null),
                (sdk.Errors, found => found is IInvocationOperation call && Argument(call, 2) is { ConstantValue: { HasValue: true, Value: var message } } format
                    && Format(message) is { } error ? (format, "receives an invalid format argument", error) : null),
                ([.. sdk.Setting?.InstanceConstructors ?? []], found => found switch {
                    IObjectCreationOperation { Arguments: var arguments } when arguments
                        .FirstOrDefault(static argument => argument.Parameter?.Ordinal is 0)?.Value is { ConstantValue: { HasValue: true, Value: var name } } given
                        && string.IsNullOrWhiteSpace(name as string) => (given, "has an empty setting name", "throws `ArgumentNullException` during construction"),
                    IObjectCreationOperation { Arguments: var arguments } when arguments
                        .FirstOrDefault(static argument => argument.Parameter?.Ordinal is 1)?.Value is { } file && IsNullConstant(SkipConversions(file))
                        => (file, "has no settings file", "throws `ArgumentNullException` during construction"),
                    IObjectCreationOperation { Type: INamedTypeSymbol { TypeArguments: [var held] } }
                        when held.TypeKind is not (TypeKind.Enum or TypeKind.TypeParameter or TypeKind.Error)
                            && !sdk.Settled.Any(settled => IsSame(settled, held))
                            && !IsSame(held, sdk.Storable) && !held.AllInterfaces.Any(face => IsSame(face, sdk.Storable))
                        => (found, $"holds `{held.Name}`, which `Setting<T>` cannot read", "throws `NotSupportedException` during construction"),
                    IObjectCreationOperation { Initializer.Initializers: var members }
                        when members.OfType<ISimpleAssignmentOperation>().Any(member => IsOneOf(TargetSymbol(member.Target), listed) && !IsNullConstant(SkipConversions(member.Value)))
                            && ExplicitParent(found) switch {
                                IFieldInitializerOperation { InitializedFields: [var field, ..] } => field,
                                IPropertyInitializerOperation { InitializedProperties: [var property, ..] } => property,
                                ISimpleAssignmentOperation { Target: IFieldReferenceOperation { Field: var field } } => field,
                                _ => (ISymbol?)null,
                            } is { } owner && (!owner.IsStatic || owner.ContainingType.IsGenericType)
                        => (found, $"is held by `{DisplayName(owner)}`, where the static fields of non-generic types alone are read", "never lists it in Preferences"),
                    _ => null,
                }),
                (sdk.SandBox, found => found is IFieldReferenceOperation field && IsWriteOnly(field)
                    ? (field, "is assigned in place of `+=` or `-=`", "drops every other handler") : null),
            }.Select(row => new AnalyzerAction.MemberReference(row.Members, (found, _) => {
                if (row.Refuses(found) is { } refusal)
                    Report(findings, found, refusal.Site, refusal.What, refusal.Consequence);
            })),
            Addition(host, sdk, findings),
            Naming(host, findings),
            Validation(host, findings),
            Metadata(host, findings),
            Loading(host, findings),
        ];
    }

    // --- [TYPES]

    private static AnalyzerAction.Symbol Conversions(CompilationStart host, GrasshopperSymbols sdk, Harvest findings) {
        INamedTypeSymbol? repository = host.Type("T:Grasshopper2.Types.Conversion.ConversionRepository");
        Lazy<ILookup<ISymbol, ITypeSymbol>> standard = new(() => (
            from owner in host.Type("T:Grasshopper2.Types.ConversionMethods.StringConversions")?.ContainingNamespace.GetTypeMembers() ?? []
            where repository is not null && InheritsFrom(owner, repository)
            from method in owner.GetMembers().OfType<IMethodSymbol>()
            where method.DeclaredAccessibility is Accessibility.Public && FindAttribute(method, sdk.Merit) is { } mark && Converted(method, mark, sdk) is null
            select method.Parameters).ToLookup(static ISymbol (pair) => pair[0].Type, static pair => pair[1].Type, SymbolEqualityComparer.Default));

        return new AnalyzerAction.Symbol([SymbolKind.Method], (symbol, _) => {
            if (symbol is not IMethodSymbol { ContainingType: { } owner } method || FindAttribute(method, sdk.Merit) is not { } mark) return;
            Diagnostic Refused(string what, string consequence) => Diagnostic.Create(Descriptors.RejectedDeclaration, method.Locations[0], method.Name, what, consequence);

            if (Converted(method, mark, sdk) is { } refusal) {
                findings.Report(Refused(refusal, "never adds it as a conversion"));
            } else if (repository is not null && InheritsFrom(owner, repository) && !owner.IsAbstract) {
                if (owner.IsGenericType)
                    findings.Export(method, Refused("belongs to an open conversion repository", "cannot discover it without a closed delegate"));
                else if (Discovered(owner) && method is { DeclaredAccessibility: Accessibility.Public, Parameters: [{ Type: var input }, { Type: var output }] }) {
                    if (standard.Value[input].Contains(output, SymbolEqualityComparer.Default))
                        findings.Report(Refused("converts a pair Grasshopper already converts", "keeps its own conversion"));
                    else
                        findings.Pair(input, output, Refused("converts a pair another method converts", "keeps whichever it discovers first"));
                }
            }
        });
    }

    private static AnalyzerAction.Symbol Types(CompilationStart host, GrasshopperSymbols sdk, Harvest findings) {
        INamedTypeSymbol? plugin = host.Type("T:Grasshopper2.Framework.Plugin");
        INamedTypeSymbol? contract = host.Type("T:Grasshopper2.Types.Assistant.ITypeAssistant");
        INamedTypeSymbol? assistant = host.Type("T:Grasshopper2.Types.Assistant.TypeAssistant`1");
        INamedTypeSymbol? identity = host.Type(typeof(System.Runtime.InteropServices.GuidAttribute));
        bool identified = host.Compilation.Assembly.GetAttributes().Any(mark => IsSame(mark.AttributeClass, identity)
            && mark.ConstructorArguments is [{ Value: string text }] && Guid.TryParse(text, out Guid id) && id != Guid.Empty);
        ImmutableArray<(ISymbol First, ISymbol Second, ISymbol Support, bool Stored, string Consequence)> pairs = [
            .. from row in new[] {
                   (First: "Format", Second: "Parse", Support: "ZupportsRoundTripping", Stored: false, Consequence: "treats the type as having no text form"),
                   (First: "Write", Second: "Read", Support: "ZupportsReadWrite", Stored: true, Consequence: "treats the type as unable to be stored"),
               }
               from first in host.Members($"O:Grasshopper2.Types.Assistant.TypeAssistant`1.{row.First}").Take(1)
               from second in host.Members($"O:Grasshopper2.Types.Assistant.TypeAssistant`1.{row.Second}").Take(1)
               from support in host.Members($"P:Grasshopper2.Types.Assistant.ITypeAssistant.{row.Support}")
               select (first, second, support, row.Stored, row.Consequence),
        ];

        static bool Overrides(INamedTypeSymbol type, ISymbol member)
            => BaseTypesAndSelf(type).SelectMany(held => held.GetMembers(member.Name)).Any(held => !IsSame(held, member) && OverriddenMembersAndSelf(held).Any(root => IsSame(root, member)));

        ImmutableArray<(string What, string Consequence)> Refusals(INamedTypeSymbol type)
            => type switch {
                _ when plugin is not null && !identified && InheritsFrom(type, plugin) && Discovered(type)
                    => [("is declared in an assembly without a `Guid` attribute", "refuses to load the plug-in")],
                _ when !type.AllInterfaces.Any(face => IsSame(face, contract)) => [],
                _ when BaseTypesAndSelf(type).OfType<INamedTypeSymbol>().FirstOrDefault(held => IsSame(held, assistant)) is { TypeArguments: [var assisted] } => [
                    .. from pair in pairs
                       where !(pair.Stored && (IsSame(assisted, sdk.Storable) || assisted.AllInterfaces.Any(face => IsSame(face, sdk.Storable))))
                           && IsSame(type.FindImplementationForInterfaceMember(pair.Support)?.ContainingType, assistant)
                       let leads = Overrides(type, pair.First)
                       where leads != Overrides(type, pair.Second)
                       let present = leads ? pair.First : pair.Second
                       let missing = leads ? pair.Second : pair.First
                       select ($"overrides `{present.Name}` without `{missing.Name}`", pair.Consequence),
                ],
                _ when assistant is not null && Discovered(type)
                    => [("implements `ITypeAssistant` without deriving `TypeAssistant<T>`", "cannot return it from `TypeAssistantServer.FindConstructor<T>`")],
                _ => [],
            };

        return new AnalyzerAction.Symbol([SymbolKind.NamedType], (symbol, _) => {
            if (symbol is not INamedTypeSymbol { TypeKind: TypeKind.Class, IsAbstract: false } type) return;
            foreach ((string what, string consequence) in Refusals(type))
                findings.Report(Diagnostic.Create(Descriptors.RejectedDeclaration, type.Locations[0], type.Name, what, consequence));
        });
    }

    private static bool Discovered(INamedTypeSymbol type)
        => type is { IsAbstract: false, IsGenericType: false } && Harvest.Exported(type)
        && type.InstanceConstructors.Any(static held => held is { Parameters.IsEmpty: true, DeclaredAccessibility: Accessibility.Public });

    // --- [MEMBERS]

    private static AnalyzerAction.MemberReference Registration(CompilationStart host, GrasshopperSymbols sdk, Harvest findings) {
        INamedTypeSymbol? reflection = host.Type(typeof(System.Reflection.MethodInfo));
        ImmutableArray<ISymbol> lookups = host.Members($"O:{typeof(Type).FullName}.{nameof(Type.GetMethod)}");
        ImmutableArray<ISymbol> methods = host.Members($"P:{typeof(Delegate).FullName}.{nameof(Delegate.Method)}");

        string? Refusal(IOperation origin, DataFlow flow)
            => origin switch {
                IInvocationOperation { Instance: { } owner } lookup when IsOneOf(lookup.TargetMethod, lookups) && flow.ReachingDefinitions(owner).Any(sdk.OpenType)
                    => "receives a method on an open generic type",
                IMethodReferenceOperation { Method: var method } when FindAttribute(method, sdk.Merit) is { } mark && Converted(method.OriginalDefinition, mark, sdk) is null
                    => Converted(method, mark, sdk),
                _ => null,
            };
        ImmutableArray<ISymbol> Found(IOperation origin, DataFlow flow)
            => origin is IInvocationOperation { Instance: { } owner } lookup && IsOneOf(lookup.TargetMethod, lookups)
                && Argument(lookup, 0) is { ConstantValue: { HasValue: true, Value: string name } }
                ? [.. flow.ReachingDefinitions(owner).Select(static held => (held as ITypeOfOperation)?.TypeOperand)
                    .OfType<INamedTypeSymbol>().Where(static held => !held.IsUnboundGenericType).SelectMany(held => held.GetMembers(name))]
                : [];

        return new AnalyzerAction.MemberReference(sdk.Registrations, (found, analysis) => {
            if (found is not IInvocationOperation call) return;
            if (call.Arguments is [{ Value: var value, Parameter: { } parameter }]) {
                bool conversion = IsSame(parameter.Type, reflection);
                if (IsNullConstant(SkipConversions(value))) {
                    Report(findings, call, value, "receives null", conversion ? "throws `ArgumentNullException`" : "refuses to register it");
                    return;
                }

                if (conversion) {
                    DataFlow flow = host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken);
                    ImmutableArray<IOperation> origins = flow.ReachingDefinitions(value,
                        held => held is IPropertyReferenceOperation read && IsOneOf(read.Property, methods) ? read.Instance : null);
                    foreach (ISymbol member in origins.SelectMany(origin => Found(origin, flow))) findings.Register(member);
                    findings.Register(origins.Where(origin => Found(origin, flow).IsEmpty));
                    if (origins.Select(origin => Refusal(origin, flow)).OfType<string>().FirstOrDefault() is { } why)
                        Report(findings, call, value, why, "never adds it as a conversion");
                }
            }

            if (IsResultDiscarded(call)) Report(findings, call, call, "discards the registration result", "can reject registration without the caller seeing the failure");
        });
    }

    private static AnalyzerAction.MemberReference Addition(CompilationStart host, GrasshopperSymbols sdk, Harvest findings) {
        ImmutableArray<ISymbol> removals = host.Members(
            "O:Grasshopper2.Components.ComponentParameters.RemoveInput", "O:Grasshopper2.Components.ComponentParameters.RemoveOutput");
        IOperation? Given(IOperation held)
            => held is IInvocationOperation call && IsOneOf(call.TargetMethod, sdk.Adders)
                ? call.Arguments.FirstOrDefault(argument => IsSame(argument.Parameter?.Type, sdk.Parameter))?.Value : null;

        return new AnalyzerAction.MemberReference(sdk.Adders, (found, analysis) => {
            if (Given(found) is not { } given) return;
            if (IsNullConstant(SkipConversions(given))) {
                Report(findings, found, given, "receives a null parameter", "cannot add it");
                return;
            }

            DataFlow flow = host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken);
            if (flow.ReachingDefinitions(given) is [not (IPropertyReferenceOperation or IInvocationOperation)]
                && flow.Before(found, held => held.Syntax != found.Syntax
                    && (IsOneOf(TargetSymbol(held), removals) || (Given(held) is { } prior && flow.SameOrigin(given, prior, static _ => false)))) is ( { IsEmpty: false } nearest, false)
                && nearest.All(held => Given(held) is not null))
                Report(findings, found, given, "receives a parameter an earlier call already added", "throws `ArgumentException`");
        });
    }

    private static AnalyzerAction.MemberReference Naming(CompilationStart host, Harvest findings) {
        ImmutableArray<ISymbol> names = host.Members("P:Grasshopper2.Doc.IDocumentObject.UserName", "P:Grasshopper2.Doc.DocumentObject.UserName");
        ImmutableArray<ISymbol> maintenance = host.Members("O:Grasshopper2.Components.Component.VariableParameterMaintenance");
        ImmutableArray<ISymbol> slots = host.Members(
            "O:Grasshopper2.Components.ComponentParameters.Input", "O:Grasshopper2.Components.ComponentParameters.Output",
            "P:Grasshopper2.Components.ComponentParameters.Inputs", "P:Grasshopper2.Components.ComponentParameters.Outputs");

        static bool Generated(IOperation value)
            => value.ConstantValue is { HasValue: true, Value: var text } ? text is string { Length: > 0 }
                : SkipConversions(value) is IInterpolatedStringOperation shown
                    && shown.Descendants().All(static held => held.Type?.SpecialType is not SpecialType.System_String || held.ConstantValue.HasValue);

        return new AnalyzerAction.MemberReference(names, (found, analysis) => {
            if (found is IPropertyReferenceOperation { Instance: { } owner, Parent: ISimpleAssignmentOperation { Target: var target, Value: var value } } && target == found
                && Generated(value) && OverriddenMembersAndSelf(analysis.ContainingSymbol).Any(held => IsOneOf(held, maintenance))
                && host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                && flow.ReachingDefinitions(owner, static held
                    => held is IVariableDeclaratorOperation { Parent: IForEachLoopOperation { Collection: var all } } ? all : null) is { IsEmpty: false } origins
                && origins.All(origin => IsOneOf(TargetSymbol(origin), slots))
                && !flow.Guarded(found, (condition, _) => condition.DescendantsAndSelf().Any(held => IsOneOf(TargetSymbol(held), names))))
                Report(findings, found, found, "is assigned a generated name", "replaces the name the user typed on every load, assign `FallbackName`");
        });
    }

    private static AnalyzerAction.MemberReference Validation(CompilationStart host, Harvest findings) {
        INamedTypeSymbol? mode = host.Type("T:Grasshopper2.Doc.SolutionMode");
        ImmutableArray<ISymbol> starts = host.Members("O:Grasshopper2.Doc.SolutionServer.StartWait", "O:Grasshopper2.Doc.SolutionServer.Start");
        ImmutableArray<ISymbol> awaited = host.Members("P:System.Threading.Tasks.Task`1.Result", "O:System.Threading.Tasks.Task`1.ConfigureAwait");
        ImmutableArray<ISymbol> unvalidated = host.Members("F:Grasshopper2.Doc.SolutionMode.Regular", "F:Grasshopper2.Doc.SolutionMode.Headless");
        ImmutableArray<ISymbol> reads = host.Members("M:Grasshopper2.Doc.Solution.IsParameterHashValid(Grasshopper2.Parameters.IParameter)",
            "P:Grasshopper2.Doc.Solution.InvalidParameters");
        ImmutableHashSet<object> modes = [.. unvalidated.OfType<IFieldSymbol>().Select(static field => field.ConstantValue).OfType<object>()];

        static IOperation? Owner(IOperation held)
            => held switch {
                IInvocationOperation read => read.Instance,
                IPropertyReferenceOperation read => read.Instance,
                _ => null,
            };
        bool Unvalidated(ImmutableArray<IArgumentOperation> arguments)
            => arguments.Any(argument => IsSame(argument.Parameter?.Type, mode)
                && argument.Value.ConstantValue is { HasValue: true, Value: { } value } && modes.Contains(value));

        return new AnalyzerAction.MemberReference(reads, (found, analysis) => {
            if (Owner(found) is { } solution
                && host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(solution, held
                    => held is IAwaitOperation { Operation: var pending } ? pending : IsOneOf(TargetSymbol(held), awaited) ? Owner(held) : null) is { IsEmpty: false } origins
                && origins.All(origin => origin switch {
                    IInvocationOperation call when IsOneOf(call.TargetMethod, starts) => call.TargetMethod.Parameters.IsEmpty || Unvalidated(call.Arguments),
                    IObjectCreationOperation { Arguments: var arguments } => Unvalidated(arguments),
                    _ => false,
                }))
                Report(findings, found, found, "reads a solution started without validation", "has no validation results to return");
        });
    }

    private static AnalyzerAction.MemberReference Metadata(CompilationStart host, Harvest findings) {
        INamedTypeSymbol? name = host.Type("T:Grasshopper2.Data.Meta.MetaName");
        INamedTypeSymbol? large = host.Type(typeof(System.Numerics.BigInteger));
        ImmutableArray<ISymbol> writes = host.Members("M:Grasshopper2.Data.Meta.MetaData.Add(Grasshopper2.Data.Meta.MetaName,System.Int32)");
        ImmutableArray<ISymbol> reads = host.Members(
            "M:Grasshopper2.Data.Meta.MetaData.Get``1(Grasshopper2.Data.Meta.MetaName,``0@)",
            "M:Grasshopper2.Data.Meta.MetaData.Get``1(Grasshopper2.Data.Meta.MetaName,Grasshopper2.Data.Meta.MetaName,``0@)",
            "M:Grasshopper2.Data.Meta.MetaDataExtensions.TryGet``1(Grasshopper2.Data.Meta.MetaData,Grasshopper2.Data.Meta.MetaName,``0@)",
            "M:Grasshopper2.Data.Meta.MetaDataExtensions.TryGet``1(Grasshopper2.Data.Meta.MetaData,Grasshopper2.Data.Meta.MetaName,Grasshopper2.Data.Meta.MetaName,``0@)");
        return new AnalyzerAction.MemberReference(reads, (found, analysis) => {
            if (found is IInvocationOperation { TargetMethod.TypeArguments: [var type] } call && IsSame(type, large) && Receiver(call) is { } metadata
                && call.Arguments.Where(argument => IsSame(argument.Parameter?.Type, name)).OrderBy(static argument => argument.Parameter?.Ordinal).FirstOrDefault() is { Value: var key }
                && host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                && flow.ReachingDefinitions(metadata) is [IInvocationOperation added] && IsOneOf(added.TargetMethod, writes)
                && Argument(added, 0) is { } original && flow.SameOrigin(original, key, static _ => true))
                Report(findings, found, found, "requests `BigInteger` from an `int` entry", "throws while unboxing instead of widening the integer");
        });
    }

    private static AnalyzerAction.MemberReference Loading(CompilationStart host, Harvest findings) {
        ImmutableArray<ISymbol> loads = host.Members(
            "M:Grasshopper2.Doc.DocumentIO.Open(System.String,System.Collections.Generic.IEnumerable{Grasshopper2.Doc.Document},System.Action{Grasshopper2.Doc.Document})");
        ImmutableArray<ISymbol> unattended = host.Members("P:Rhino.RhinoApp.IsRunningHeadless", "P:Rhino.RhinoApp.IsRunningUnattended");
        IParameterSymbol? resolves = host.Members("M:Grasshopper2.Doc.DocumentIO.#ctor(Grasshopper2.Doc.Document,System.Boolean,System.Boolean,System.Boolean,System.Boolean)")
            .OfType<IMethodSymbol>().SelectMany(static member => member.Parameters).SingleOrDefault(static parameter => parameter.Name is "resolvePlugins");
        return new AnalyzerAction.MemberReference(loads, (found, analysis) => {
            if (found is IInvocationOperation { Instance: { } source }
                && host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                && flow.ReachingDefinitions(source) is [IObjectCreationOperation { Arguments: var arguments }]
                && arguments.Any(argument => IsSame(argument.Parameter, resolves) && argument.Value.ConstantValue is { HasValue: true, Value: true })
                && flow.Guarded(found, (condition, outcome) => outcome && IsOneOf(TargetSymbol(SkipConversions(condition)), unattended)))
                Report(findings, found, found, "opens a file with plug-in resolution enabled on a headless path", "can open a missing plug-in dialog");
        });
    }

    private static void Report(Harvest findings, IOperation found, IOperation site, string what, string consequence)
        => findings.Report(Diagnostic.Create(Descriptors.RejectedDeclaration, site.Syntax.GetLocation(),
            TargetSymbol(found) is { } member ? DisplayName(member) : found.Syntax.ToString(), what, consequence));

    private static string? Converted(IMethodSymbol method, AttributeData mark, GrasshopperSymbols sdk)
        => method switch {
            { ReturnsVoid: false } => "returns a value",
            { IsGenericMethod: true } => "is a generic method",
            { IsStatic: false } => "requires an instance to bind its open delegate",
            { Parameters: not [{ RefKind: RefKind.None }, { RefKind: RefKind.Out }] } => "takes other than one input and one `out` result",
            { Parameters: [var input, var output] } when SymbolEqualityComparer.Default.Equals(input.Type, output.Type) => "converts a type to itself",
            { Parameters: [var input, var output] } when input.Type.IsRefLikeType || output.Type.IsRefLikeType
                || input.Type.TypeKind is TypeKind.Pointer or TypeKind.FunctionPointer || output.Type.TypeKind is TypeKind.Pointer or TypeKind.FunctionPointer
                => "takes a type the conversion delegate cannot use as a generic argument",
            _ when mark.ConstructorArguments is [{ Value: var merit }] && sdk.Zilch.Any(zilch => Equals(zilch.ConstantValue, merit)) => "has merit `Zilch`",
            _ => null,
        };

    private static string? Format(object? message) {
        if (message is not string format) return "throws `ArgumentNullException`";
        try {
            _ = string.Format(System.Globalization.CultureInfo.InvariantCulture, format, "", "");
            return null;
        } catch (FormatException) {
            return "throws `FormatException`";
        }
    }
}
