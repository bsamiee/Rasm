using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.Grasshopper.Registration;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record RegistrationFact {
    internal sealed record Binding(ISymbol? Destination, ISymbol Value) : RegistrationFact;

    internal sealed record IncompleteStore(INamedTypeSymbol Type) : RegistrationFact;

    internal sealed record Rejection(Diagnostic Diagnostic) : RegistrationFact;
}

internal sealed class Registrations(CompilationStart host, GrasshopperSymbols sdk) : ScopeAnalyzer<RegistrationFact, CompilationAnalysisContext> {
    private readonly INamedTypeSymbol? _reader = host.Type("T:GrasshopperIO.IReader");
    private readonly ImmutableArray<ISymbol> _stores = host.Members("M:Grasshopper2.Doc.DocumentObject.Store(GrasshopperIO.IWriter)");
    private readonly ImmutableArray<ISymbol> _restorations = host.Members("O:GrasshopperIO.IO.RegisterRestorableType");
    private readonly ImmutableArray<ISymbol> _genericDefinitions = host.Members($"M:{typeof(Type).FullName}.{nameof(Type.GetGenericTypeDefinition)}");
    private readonly ImmutableArray<ISymbol> _genericConstructions = host.Members($"O:{typeof(Type).FullName}.{nameof(Type.MakeGenericType)}");
    private readonly ImmutableArray<ISymbol> _registrations = host.Members(
        "M:Grasshopper2.Types.Conversion.ConversionServer.TryAddConversion(System.Reflection.MethodInfo)", "O:Grasshopper2.Types.Assistant.TypeAssistantServer.Register");
    private readonly object? _zilch = (host.Member("F:Grasshopper2.Types.Conversion.Merit.Zilch") as IFieldSymbol)?.ConstantValue;
    private readonly INamedTypeSymbol? _repository = host.Type("T:Grasshopper2.Types.Conversion.ConversionRepository");
    private readonly INamedTypeSymbol? _methodInfo = host.Type(typeof(System.Reflection.MethodInfo));
    private readonly ImmutableArray<ISymbol> _lookups = host.Members($"O:{typeof(Type).FullName}.{nameof(Type.GetMethod)}");
    private readonly ImmutableArray<ISymbol> _delegateMethods = host.Members($"P:{typeof(Delegate).FullName}.{nameof(Delegate.Method)}");

    internal override ImmutableArray<OperationKind> Kinds { get; } = [OperationKind.Invocation, OperationKind.MethodReference, OperationKind.TypeOf];

    internal override bool ReadsBlocks => sdk.DocumentObject is not null && _reader is not null;

    internal static Diagnostic Rejected(ISymbol declaration, string fault, string consequence)
        => Diagnostic.Create(Descriptors.RejectedDeclaration, declaration.Locations[0], declaration.Name, fault, consequence);

    protected override IEnumerable<RegistrationFact> Facts(IOperation operation, OperationAnalysisContext analysis)
        => operation switch {
            IInvocationOperation call when IsOneOf(call.TargetMethod, _restorations) && Argument(call, 0) is { } type
                => Restorations(type, host.Flow(analysis)),
            IInvocationOperation call when IsOneOf(call.TargetMethod, _registrations) && call.Arguments is [{ Value: var value, Parameter.Type: var type }]
                => Conversion(call, value, IsSame(type, _methodInfo), analysis),
            IInvocationOperation { TargetMethod: var method } when (method.IsGenericMethod || method.ContainingType.IsGenericType) && IsInSource(method)
                => Iterate(method.ContainingType, static type => type.ContainingType).SelectMany(static type => GenericArguments(type.TypeParameters, type.TypeArguments))
                    .Concat(GenericArguments(method.TypeParameters, method.TypeArguments)),
            _ when Referenced(operation) is (INamedTypeSymbol { IsGenericType: true, IsUnboundGenericType: false } or IMethodSymbol { ContainingType.IsGenericType: true }) and var member
                && Destination(operation, analysis.ContainingSymbol) is { } destination => [new RegistrationFact.Binding(destination, member)],
            _ => [],
        };

    protected override IEnumerable<RegistrationFact> Facts(OperationBlockAnalysisContext block)
        => block is { OwningSymbol: IMethodSymbol { ContainingType: var type } method, OperationBlocks: [var body, ..] } && IsDocumentObject(type)
            ? method switch {
                { MethodKind: MethodKind.Constructor } when Root(body) is IConstructorBodyOperation { Initializer: { } initializer }
                    => from call in initializer.DescendantsAndSelf().OfType<IInvocationOperation>().Where(static call => call.TargetMethod.MethodKind is MethodKind.Constructor).Take(1)
                       from parameter in call.TargetMethod.Parameters.Where(AcceptsReader)
                       let argument = Argument(call, parameter.Ordinal)
                       where argument is not null
                       let origins = host.Flow(body, block.GetControlFlowGraph(body), block.CancellationToken).ReachingDefinitions(argument,
                           step => step is IInvocationOperation { Type: { } result } prepare && _reader is { } reader
                               && host.Compilation.ClassifyCommonConversion(result, reader) is { IsIdentity: true } or { IsImplicit: true, IsReference: true }
                               && prepare.Arguments.Where(arg => arg.Parameter is { RefKind: RefKind.None } input && IsSame(input.Type, reader)).ToArray() is [var supplied]
                               ? supplied.Value : null)
                       from read in origins.OfType<IParameterReferenceOperation>()
                       where origins.Length is 1 && IsSame(read.Parameter.ContainingSymbol, method) && AcceptsReader(read.Parameter)
                       select new RegistrationFact.Binding(read.Parameter, OriginalDeclaration(parameter)),
                { IsOverride: true } when IsStore(method) && host.Flow(body, block.GetControlFlowGraph(body), block.CancellationToken) is var flow
                    && flow.Before(Root(body), operation => operation is IInvocationOperation { Instance.Syntax: BaseExpressionSyntax } call && IsStore(call.TargetMethod)
                        && Argument(call, 0) is { } writer && flow.ReachingDefinitions(writer) is { IsEmpty: false } origins
                        && origins.All(origin => IsSame(Variable(origin), method.Parameters[0]))).FromEntry => [new RegistrationFact.IncompleteStore(type)],
                _ => [],
            }
            : [];

    protected override IEnumerable<Diagnostic> Find(ImmutableArray<RegistrationFact> facts, CompilationAnalysisContext end) {
        ILookup<ISymbol?, ISymbol> bindings = facts.OfType<RegistrationFact.Binding>().ToLookup(static row => row.Destination, static row => row.Value, SymbolEqualityComparer.Default);
        IEnumerable<ISymbol> Reachable(IEnumerable<ISymbol> roots)
            => TraverseBreadthFirst(roots.Select(OriginalDeclaration), symbol => bindings[symbol].Select(OriginalDeclaration), DeclarationComparer.s_shared);
        ImmutableHashSet<ISymbol> registered = [with(DeclarationComparer.s_shared), .. Reachable(bindings[null])];
        ImmutableHashSet<ISymbol> incomplete = [with(DeclarationComparer.s_shared), .. facts.OfType<RegistrationFact.IncompleteStore>().Select(static fact => fact.Type)];
        ImmutableArray<INamedTypeSymbol> types = [.. CallGraph.Types(end.Compilation.Assembly.GlobalNamespace).Where(static type => type is { TypeKind: TypeKind.Class, IsAbstract: false })];
        return [
            .. facts.OfType<RegistrationFact.Rejection>().Select(static rejection => rejection.Diagnostic),
            .. Conversions(types, registered),
            .. from type in types
               where IsDocumentObject(type)
               let readers = type.InstanceConstructors.Where(constructor => constructor.Parameters is [var accepted] && AcceptsReader(accepted))
                   .Select(static constructor => constructor.Parameters[0]).ToImmutableArray()
               where readers.IsEmpty || incomplete.Contains(type) || (type.IsGenericType && RhinoCommonSymbols.IsPublic(type) && !registered.Contains(type))
                   || (type.BaseType?.InstanceConstructors.Any(constructor => constructor.Parameters.Any(AcceptsReader)) is true
                       && Reachable(readers).All(parameter => IsSame(parameter.ContainingType, type)))
               select Diagnostic.Create(Descriptors.UnstoredObject, type.Locations[0], type.Name),
        ];
    }

    // --- [RESTORATION]

    private bool IsDocumentObject(INamedTypeSymbol type) => ReadsBlocks && type.AllInterfaces.Any(contract => IsSame(contract, sdk.DocumentObject));

    private bool IsStore(IMethodSymbol method) => OverriddenMembersAndSelf(method).Any(member => IsOneOf(member, _stores));

    private bool AcceptsReader(IParameterSymbol parameter)
        => parameter.RefKind is RefKind.None && _reader is { } reader
        && host.Compilation.ClassifyCommonConversion(reader, parameter.Type) is { IsIdentity: true } or { IsImplicit: true, IsReference: true };

    private bool IsOpenType(IOperation value)
        => value is ITypeOfOperation { TypeOperand: INamedTypeSymbol { IsUnboundGenericType: true } }
            || (value is IInvocationOperation call && IsOneOf(call.TargetMethod, _genericDefinitions));

    private IEnumerable<RegistrationFact> Restorations(IOperation type, DataFlow flow) {
        ILookup<bool, IOperation> origins = flow.ReachingDefinitions(type).ToLookup(IsOpenType);
        return [
            .. origins.Contains(true) ? new[] { new RegistrationFact.Rejection(Diagnostic.Create(Descriptors.UnstoredObject, type.Syntax.GetLocation(), type.Syntax)) } : [],
            .. from origin in origins[false]
               from definition in origin is IInvocationOperation { Instance: { } generic } construction && IsOneOf(construction.TargetMethod, _genericConstructions)
                   ? flow.ReachingDefinitions(generic) : [origin]
               from binding in Bind(definition)
               select binding,
        ];
    }

    // --- [CONVERSIONS]

    internal string? SignatureFault(IMethodSymbol method, AttributeData merit)
        => method switch {
            { ReturnsVoid: false } => "returns a value",
            { IsGenericMethod: true } => "is a generic method",
            { IsStatic: false } => "requires an instance to bind its open delegate",
            { Parameters: not [{ RefKind: RefKind.None }, { RefKind: RefKind.Out }] } => "takes other than one input and one `out` result",
            { Parameters: [var input, var output] } when SymbolEqualityComparer.Default.Equals(input.Type, output.Type) => "converts a type to itself",
            _ when method.Parameters.Any(static parameter => parameter.Type is { IsRefLikeType: true } or { TypeKind: TypeKind.Pointer or TypeKind.FunctionPointer })
                => "takes a type the conversion delegate cannot use as a generic argument",
            _ when merit.ConstructorArguments is [{ Value: { } value }] && Equals(_zilch, value) => "has merit `Zilch`",
            _ => null,
        };

    private IEnumerable<RegistrationFact> Conversion(IInvocationOperation call, IOperation value, bool methodInfo, OperationAnalysisContext analysis) {
        RegistrationFact.Rejection Failure(IOperation site, string reason, string consequence)
            => new(Diagnostic.Create(Descriptors.RejectedDeclaration, site.Syntax.GetLocation(), DisplayName(call.TargetMethod), reason, consequence));
        IEnumerable<RegistrationFact> Result() => IsResultDiscarded(call)
            ? [Failure(call, "discards the registration result", "can reject registration without the caller seeing the failure")] : [];
        return IsNullConstant(SkipConversions(value)) ? [Failure(value, "receives null", methodInfo ? "throws `ArgumentNullException`" : "refuses to register it")]
            : methodInfo ? Methods(host.Flow(analysis)) : Result();

        IEnumerable<RegistrationFact> Methods(DataFlow flow) {
            ImmutableArray<IOperation> origins = flow.ReachingDefinitions(value,
                step => step is IPropertyReferenceOperation { Property: var property, Instance: var function } && IsOneOf(property, _delegateMethods) ? function : null);
            string? fault = origins.Select(origin => origin switch {
                IInvocationOperation { Instance: { } owner } lookup when IsOneOf(lookup.TargetMethod, _lookups) && flow.ReachingDefinitions(owner).Any(IsOpenType)
                    => "receives a method on an open generic type",
                IMethodReferenceOperation { Method: var method } => FindAttribute(method, sdk.Merit) switch {
                    null => "has no `Merit` attribute",
                    var merit when SignatureFault(method.OriginalDefinition, merit) is null => SignatureFault(method, merit),
                    _ => null,
                },
                _ => null,
            }).FirstOrDefault(static reason => reason is not null);
            return [
                .. fault is null ? Result() : [Failure(value, fault, "never adds it as a conversion")],
                .. origins.SelectMany(origin => origin is IInvocationOperation { Instance: { } owner } lookup && IsOneOf(lookup.TargetMethod, _lookups)
                    && Argument(lookup, 0) is { ConstantValue.Value: string name }
                    ? from definition in flow.ReachingDefinitions(owner).OfType<ITypeOfOperation>()
                      where definition.TypeOperand is INamedTypeSymbol { IsUnboundGenericType: false }
                      from member in definition.TypeOperand.GetMembers(name).OfType<IMethodSymbol>()
                      select new RegistrationFact.Binding(Destination: null, member)
                    : Bind(origin)),
            ];
        }
    }

    private IEnumerable<Diagnostic> Conversions(ImmutableArray<INamedTypeSymbol> types, ImmutableHashSet<ISymbol> registered) {
        IEnumerable<IMethodSymbol> Methods(IEnumerable<INamedTypeSymbol> owners)
            => from type in owners
               where !type.IsAbstract && InheritsFrom(type, _repository)
               from method in type.GetMembers().OfType<IMethodSymbol>()
               where method.DeclaredAccessibility is Accessibility.Public && FindAttribute(method, sdk.Merit) is { } merit && SignatureFault(method, merit) is null
               select method;

        ImmutableArray<IMethodSymbol> conversions = [.. Methods(types)];
        IEnumerable<IMethodSymbol> standard = Methods(host.Type("T:Grasshopper2.Types.ConversionMethods.StringConversions")?.ContainingNamespace.GetTypeMembers() ?? []);
        return [
            .. from method in conversions
               where method.ContainingType.IsGenericType && RhinoCommonSymbols.IsPublic(method) && !registered.Contains(method)
               select Rejected(method, "belongs to an open conversion repository", "cannot discover it without a closed delegate"),
            .. from input in conversions.Where(static method => RhinoCommonSymbols.IsDiscovered(method.ContainingType)).Concat(standard)
                   .GroupBy(static method => method.Parameters[0].Type, SymbolEqualityComparer.Default)
               from pair in input.GroupBy(static method => method.Parameters[1].Type, SymbolEqualityComparer.Default)
               where pair.Skip(1).Any()
               let builtIn = pair.Any(static method => !IsInSource(method))
               from method in pair.Where(IsInSource)
               select builtIn ? Rejected(method, "converts a pair Grasshopper already converts", "keeps its own conversion")
                   : Rejected(method, "converts a pair another method converts", "keeps whichever it discovers first"),
        ];
    }

    // --- [BINDINGS]

    private static IEnumerable<RegistrationFact.Binding> GenericArguments(ImmutableArray<ITypeParameterSymbol> parameters, ImmutableArray<ITypeSymbol> arguments)
        => parameters.Zip(arguments, static (parameter, argument) => new RegistrationFact.Binding(parameter, argument))
            .Where(static binding => binding.Value is INamedTypeSymbol { IsGenericType: true } && IsInSource(binding.Value));

    private static IEnumerable<RegistrationFact.Binding> Bind(IOperation origin)
        => (Referenced(origin) ?? TargetSymbol(origin) ?? Variable(origin)) is { } symbol ? [new(Destination: null, symbol)] : [];

    private static ISymbol? Referenced(IOperation value)
        => value switch {
            ITypeOfOperation reference => reference.TypeOperand,
            IMethodReferenceOperation reference => reference.Method,
            _ => null,
        };

    private static ISymbol? Destination(IOperation value, ISymbol container)
        => Iterate(value.Parent, static ancestor => ancestor.Parent).TakeWhile(static ancestor => ancestor is not IBlockOperation)
            .Select(ancestor => ancestor switch {
                IReturnOperation => CallGraph.EnclosingFunction(ancestor) switch {
                    IAnonymousFunctionOperation function => function.Symbol,
                    ILocalFunctionOperation function => function.Symbol,
                    _ => AssociatedMember(container),
                },
                IArgumentOperation { Parameter: { } parameter } when IsInSource(parameter) => parameter.OriginalDefinition,
                IFieldInitializerOperation { InitializedFields: [var field, ..] } => field,
                IPropertyInitializerOperation { InitializedProperties: [var property, ..] } => property,
                IVariableDeclaratorOperation declarator => declarator.Symbol,
                ISimpleAssignmentOperation { Target: var assigned } => TargetSymbol(assigned) ?? Variable(assigned),
                _ => null,
            }).FirstOrDefault(static target => target is not null);
}
