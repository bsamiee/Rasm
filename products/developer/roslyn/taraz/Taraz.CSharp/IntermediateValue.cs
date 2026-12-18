using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;

namespace Taraz.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class IntermediateValueRule() : CompilationStartAnalyzer(Descriptors.IntermediateValue) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [Spectra(host), Derivatives(host), Partitions(host), Sequences(host), Rasters(host), Quantities(host), Windows(host)];

    private static AnalyzerAction.MemberReference Reading(CompilationStart host, ImmutableArray<ISymbol> built,
        Func<IOperation, OperationAnalysisContext, (Location Site, string Built, string Direct, ImmutableArray<Edit> Edits)?> read)
        => new(built, (found, analysis) => {
            if (found.SemanticModel is { } model && !IsCapturedAsSyntax(found, host) && read(found, analysis) is (var site, var label, var direct, var edits))
                analysis.ReportDiagnostic(Descriptors.IntermediateValue.With(site, model, edits, analysis.CancellationToken, label, direct));
        });

    // --- [NUMERICS]

    private static AnalyzerAction.MemberReference Spectra(CompilationStart host) {
        INamedTypeSymbol? package = host.Type("T:MathNet.Numerics.LinearAlgebra.Matrix`1");
        ImmutableArray<ISymbol> spectrum = host.Members(
            "P:MathNet.Numerics.LinearAlgebra.Factorization.Svd`1.S",
            "P:MathNet.Numerics.LinearAlgebra.Factorization.Svd`1.Rank",
            "P:MathNet.Numerics.LinearAlgebra.Factorization.Svd`1.L2Norm",
            "P:MathNet.Numerics.LinearAlgebra.Factorization.Svd`1.ConditionNumber");
        return Reading(host, host.Members("M:MathNet.Numerics.LinearAlgebra.Matrix`1.Svd(System.Boolean)"), (found, _)
            => found is IInvocationOperation {
                Arguments: [{ Parameter: { } choice, Value: { ConstantValue: { HasValue: true, Value: true } } vectors } supplied],
            } call
                && InAssemblyOf(call.TargetMethod, package)
                && Usages(call) is { IsEmpty: false } reads
                && reads.All(read => AccessedProperty(read) is { } part && OverriddenMembersAndSelf(part.Property).Any(member => IsOneOf(member, spectrum)))
                    ? (NameLocation(call), call.TargetMethod.Name, $"pass `{choice.Name}: false`",
                        supplied.ArgumentKind is ArgumentKind.Explicit ? [Edits.Replace(vectors.Syntax, $"false")] : [])
                    : null);
    }

    private static AnalyzerAction.MemberReference Derivatives(CompilationStart host) {
        INamedTypeSymbol? package = host.Type("T:HyperJet.DDScalar");
        ImmutableDictionary<ISymbol, (int Size, IMethodSymbol Direct)> extracts = (
            from type in package?.ContainingNamespace.GetTypeMembers() ?? []
            where InAssemblyOf(type, package) && type.IsValueType && type.TypeParameters.Length is 1
            from size in type.GetMembers("Size").OfType<IFieldSymbol>().Where(static field => field.IsConst).Select(static field => field.ConstantValue).OfType<int>()
            where size > 0
            let scalar = type.TypeParameters[0]
            from form in new[] { (Extract: "GetGradient", Read: "G", Rank: 1), (Extract: "GetHessian", Read: "H", Rank: 2) }
            from read in GetMethods(type, form.Read)
            where read.IsReadOnly && IsSame(read.ReturnType, scalar) && read.Parameters.Length == form.Rank
                && read.Parameters.All(static parameter => parameter.Type.SpecialType is SpecialType.System_Int32 && parameter.RefKind is RefKind.None)
            from extract in GetMethods(type, form.Extract)
            where extract.IsReadOnly && extract.Parameters.IsEmpty && extract.ReturnType is IArrayTypeSymbol { Rank: var rank, ElementType: var element }
                && rank == form.Rank && IsSame(element, scalar)
            select (Extract: (ISymbol)extract, Site: (Size: size, Direct: read)))
            .ToImmutableDictionary(static row => row.Extract, static row => row.Site, SymbolEqualityComparer.Default);
        return Reading(host, [.. extracts.Keys], (found, _)
            => found is IInvocationOperation { Instance: { } held } call
                && Usages(call) is [{ Parent: IArrayElementReferenceOperation indexed } read] && indexed.ArrayReference == read
                && extracts.TryGetValue(OriginalDeclaration(call.TargetMethod), out (int Size, IMethodSymbol Direct) extract)
                && indexed.Indices.Length == extract.Direct.Parameters.Length
                && indexed.Indices.All(index => index.ConstantValue is { HasValue: true, Value: int at } && at >= 0 && at < extract.Size)
                && !IsWrite(indexed)
                && Iterate(indexed.Syntax.Parent, static parent => parent is ParenthesizedExpressionSyntax ? parent.Parent : null).LastOrDefault() is not RefExpressionSyntax
                && ExplicitParent(indexed) is not (IAddressOfOperation or IArgumentOperation { Parameter.RefKind: not RefKind.None })
                    ? (read == call ? indexed.Syntax.GetLocation() : NameLocation(call), call.TargetMethod.Name, $"read the coefficient with `{extract.Direct.Name}`",
                        read == call ? [Edits.Replace(indexed.Syntax, $"{held}.{extract.Direct}({indexed.Indices:,})")] : [])
                    : null);
    }

    private static AnalyzerAction.MemberReference Partitions(CompilationStart host) {
        INamedTypeSymbol? graph = host.Type("T:QuikGraph.UndirectedGraph`2");
        INamedTypeSymbol? edge = host.Type("T:QuikGraph.SUndirectedEdge`1");
        ImmutableArray<ISymbol> vertices = host.Members("O:QuikGraph.UndirectedGraph`2.AddVertex", "O:QuikGraph.UndirectedGraph`2.AddVertexRange");
        ImmutableArray<ISymbol> edges = host.Members("O:QuikGraph.UndirectedGraph`2.AddEdge", "O:QuikGraph.UndirectedGraph`2.AddEdgeRange");
        IMethodSymbol? Added(IOperation held, IInvocationOperation partition)
            => ExplicitParent(held) is IInvocationOperation { Instance: { } receiver, TargetMethod: var method } call && SkipConversions(receiver) == held && IsResultDiscarded(call)
                && ContainingBody(held) == ContainingBody(partition) && call.Syntax.SpanStart < partition.Syntax.SpanStart && (IsOneOf(method, vertices) || IsOneOf(method, edges))
                    ? method
                    : null;

        return Reading(
            host,
            host.Type("T:QuikGraph.Collections.ForestDisjointSet`1") is null ? [] : host.Members("O:QuikGraph.Algorithms.AlgorithmExtensions.ConnectedComponents"),
            (found, analysis) => found is IInvocationOperation call && Receiver(call) is { } receiver
                && SkipConversions(receiver) is ILocalReferenceOperation { Local: { Type: INamedTypeSymbol { TypeArguments: [_, var carried] } built } local } read
                && IsSame(built, graph) && IsSame(carried, edge)
                && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(read)
                    is [IObjectCreationOperation { Arguments.IsEmpty: true, Initializer: null, Type: var made } creation]
                && SymbolEqualityComparer.Default.Equals(made, built)
                && FirstAncestor<IBlockOperation>(creation, static _ => true)?.Syntax == FirstAncestor<IBlockOperation>(call, static _ => true)?.Syntax
                && References(call, local).Where(held => held != read).Select(held => Added(held, call)).ToImmutableArray() is [{ } first, ..] population
                && IsOneOf(first, vertices) && population.Any(method => IsOneOf(method, edges)) && !population.Contains(null)
                    ? (read.Syntax.GetLocation(), local.Name, "union the pairs with `ForestDisjointSet<T>`", [])
                    : null);
    }

    // --- [BUFFERS]

    private static AnalyzerAction.MemberReference Sequences(CompilationStart host) {
        INamedTypeSymbol? index = host.Type("T:System.Index");
        RuntimeSymbols runtime = host.Table(static held => new RuntimeSymbols(held));
        ImmutableArray<ISymbol> buffers = host.Members("M:Microsoft.IO.RecyclableMemoryStream.GetBuffer");
        ImmutableArray<ISymbol> lengths = host.Members("P:Microsoft.IO.RecyclableMemoryStream.Length");
        IMethodSymbol? sequence = host.Members("M:Microsoft.IO.RecyclableMemoryStream.GetReadOnlySequence").OfType<IMethodSymbol>().FirstOrDefault();
        IMethodSymbol? copied = host.Members("O:System.Buffers.BuffersExtensions.ToArray").OfType<IMethodSymbol>().FirstOrDefault();
        ImmutableArray<ISymbol> hashes = host.Members(
            "O:System.IO.Hashing.XxHash32.HashToUInt32", "O:System.IO.Hashing.XxHash64.HashToUInt64", "O:System.IO.Hashing.XxHash3.HashToUInt64",
            "O:System.IO.Hashing.XxHash128.HashToUInt128", "O:System.IO.Hashing.Crc32.HashToUInt32", "O:System.IO.Hashing.Crc64.HashToUInt64");
        IOperation? Origin(IOperation value, DataFlow flow)
            => flow.ReachingDefinitions(value, held
                => held is IConversionOperation { OperatorMethod.ContainingType: var owner, Operand: var operand } && IsSame(owner, index) ? operand : null) is [var origin] ? origin : null;
        (IOperation Slice, IOperation? Start, IOperation? End)? Sliced(IOperation read)
            => read.Parent switch {
                IImplicitIndexerReferenceOperation { Argument: IRangeOperation range } slice => (slice, range.LeftOperand, range.RightOperand),
                IArrayElementReferenceOperation { Indices: [IRangeOperation range] } slice => (slice, range.LeftOperand, range.RightOperand),
                _ => FirstAncestor<IInvocationOperation>(read, call => IsOneOf(call.TargetMethod, runtime.Spans)) is { Arguments.Length: 3 } span
                    && Receiver(span) is { } array && SkipConversions(array) == read
                    && Iterate(span.Parent, static held => held.Parent).FirstOrDefault(static held => held is not IConversionOperation { IsImplicit: true })
                        is IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation hash }
                    && IsOneOf(hash.TargetMethod, hashes)
                        ? (span, Argument(span, ordinal: 1), Argument(span, ordinal: 2))
                        : null,
            };
        bool Unchanged(ISymbol stream, IOperation slice, ImmutableArray<IOperation> taken, DataFlow flow)
            => stream is ILocalSymbol or IParameterSymbol
            && References(slice, stream).Where(static use => !IsInside<INameOfOperation>(use)).All(use => ContainingBody(use) == ContainingBody(slice) && ExplicitParent(use) switch {
                IPropertyReferenceOperation read when !IsWrite(read) => true,
                IInvocationOperation call when IsOneOf(call.TargetMethod, buffers) => true,
                (IPropertyReferenceOperation or IInvocationOperation or IArgumentOperation { Parent: IInvocationOperation }) and var held
                    => (held is IArgumentOperation { Parent: { } passed } ? passed : held) is var change
                    && taken.All(origin => !flow.Reaches(origin, change, static _ => false) || !flow.Reaches(change, slice, step => step.Syntax == origin.Syntax)),
                _ => false,
            });
        bool Whole(IInvocationOperation buffer, ISymbol stream, IOperation read, DataFlow flow)
            => Sliced(read) is (var slice, var start, { } end)
            && (start is null || Origin(start, flow)?.ConstantValue.Value is 0)
            && Origin(end, flow) is IPropertyReferenceOperation { Instance: { } measured } length && IsOneOf(length.Property, lengths) && IsSame(Steady(measured), stream)
            && ((read == buffer && end.Syntax.Span.Contains(length.Syntax.Span)) || Unchanged(stream, slice, [buffer, length], flow));

        return Reading(host, buffers, (found, analysis)
            => found is IInvocationOperation { Instance: { } instance } buffer && sequence is not null && Steady(instance) is { } stream
                && Usages(buffer) is [var first, ..] reads && Sliced(first) is (var slice, _, { } end)
                && host.Flow(buffer, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                && reads.All(read => Whole(buffer, stream, read, flow))
                    ? (buffer.Syntax.GetLocation(), buffer.TargetMethod.Name,
                        slice == first.Parent ? $"copy `{sequence.Name}` into the final array" : $"hash each segment of `{sequence.Name}`",
                        slice == buffer.Parent && copied is not null && end.DescendantsAndSelf().Any(part => IsOneOf(TargetSymbol(part), lengths))
                            ? [Edits.Replace(slice.Syntax, $"{instance}.{sequence}().{copied}()")]
                            : [])
                    : null);
    }

    private static ISymbol? Steady(IOperation instance)
        => SkipConversions(instance) switch {
            ILocalReferenceOperation { Local.RefKind: RefKind.None } local => local.Local,
            IParameterReferenceOperation { Parameter.RefKind: RefKind.None } parameter => parameter.Parameter,
            IFieldReferenceOperation {
                Field: { IsReadOnly: true, RefKind: RefKind.None } field,
                Instance: null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance },
            } => field,
            _ => null,
        };

    private static AnalyzerAction.MemberReference Rasters(CompilationStart host) {
        INamedTypeSymbol? stream = host.Type(typeof(Stream));
        INamedTypeSymbol? options = host.Type("T:SkiaSharp.SKPngEncoderOptions");
        ImmutableArray<ISymbol> formats = host.Members("F:SkiaSharp.SKEncodedImageFormat.Png", "F:Eto.Drawing.ImageFormat.Png", "P:System.Drawing.Imaging.ImageFormat.Png");
        ImmutableArray<ISymbol> encoders = host.Members(
            "O:SkiaSharp.SKImage.Encode", "O:SkiaSharp.SKBitmap.Encode", "O:SkiaSharp.SKPixmap.Encode", "O:Eto.Drawing.Bitmap.ToByteArray", "O:Eto.Drawing.Bitmap.Save",
            "O:System.Drawing.Image.Save");
        ImmutableArray<ISymbol> decoders = [
            .. host.Members(
                    "O:SkiaSharp.SKImage.FromEncodedData", "O:SkiaSharp.SKBitmap.Decode", "O:SkiaSharp.SKCodec.Create", "O:System.Drawing.Image.FromStream",
                    "O:Eto.Drawing.Bitmap.#ctor", "O:Eto.Drawing.Icon.#ctor", "O:System.Drawing.Bitmap.#ctor")
                .Where(member => member is not IMethodSymbol { MethodKind: MethodKind.Constructor } made
                    || made.Parameters.Any(parameter => IsSame(parameter.Type, stream) || parameter.Type is IArrayTypeSymbol { ElementType.SpecialType: SpecialType.System_Byte })),
        ];
        ImmutableArray<ISymbol> copies = host.Members(
            $"O:{typeof(MemoryStream).FullName}.{nameof(MemoryStream.ToArray)}", $"O:{typeof(MemoryStream).FullName}.{nameof(MemoryStream.GetBuffer)}",
            "O:SkiaSharp.SKData.ToArray", "O:SkiaSharp.SKData.AsSpan", "O:SkiaSharp.SKData.AsStream");
        ImmutableArray<IMethodSymbol> writes = GetMethods(
            stream, nameof(Stream.SetLength), nameof(Stream.Write), nameof(Stream.WriteByte), nameof(Stream.WriteAsync), nameof(Stream.BeginWrite));
        ImmutableArray<IMethodSymbol> copiesTo = GetMethods(stream, nameof(Stream.CopyTo), nameof(Stream.CopyToAsync));
        bool Streamed(ITypeSymbol? type) => stream is not null && InheritsFrom(type, stream);
        bool Chosen(IOperation value, ISymbol format)
            => format is IFieldSymbol { HasConstantValue: true } field && value.ConstantValue is { HasValue: true } supplied
                ? Equals(supplied.Value, field.ConstantValue)
                : SkipConversions(value) is IMemberReferenceOperation reference && IsSame(reference.Member, format);
        bool Png(IInvocationOperation call)
            => call.Arguments.Any(argument => argument.Parameter is { Type: var type }
                && (IsSame(type, options) || formats.Any(format => IsSame(type, format.ContainingType) && Chosen(argument.Value, format))));
        IOperation? Copied(IOperation held) => held is IInvocationOperation { Instance: { } source } call && IsOneOf(call.TargetMethod, copies) ? source : null;
        bool Carries(IOperation input, IOperation observed, DataFlow flow)
            => flow.ReachingDefinitions(input).Any(origin => origin == observed
                || (origin is IParameterReferenceOperation sent && observed is IParameterReferenceOperation read && IsSame(sent.Parameter, read.Parameter)));
        bool Encodes(IInvocationOperation prior, IOperation observed, DataFlow flow)
            => IsOneOf(prior.TargetMethod, encoders) && prior.Arguments.Any(output => Streamed(output.Parameter?.Type) && Carries(output.Value, observed, flow));
        bool Overwrites(IInvocationOperation prior, IOperation observed, DataFlow flow)
            => (prior.Instance is { } target && OverriddenMembersAndSelf(prior.TargetMethod).Any(method => IsOneOf(method, writes)) && Carries(target, observed, flow))
            || (OverriddenMembersAndSelf(prior.TargetMethod).Any(method => IsOneOf(method, copiesTo)) && Argument(prior, 0) is { } destination && Carries(destination, observed, flow));
        IEnumerable<IInvocationOperation> Prior(IOperation decoder, IOperation observed, DataFlow flow)
            => flow.Before(decoder, held => held is IInvocationOperation prior && (Encodes(prior, observed, flow) || Overwrites(prior, observed, flow))).Nearest
                .OfType<IInvocationOperation>().Where(prior => Encodes(prior, observed, flow));
        IInvocationOperation? Encoder(IOperation decoder, DataFlow flow)
            => (from argument in decoder.ChildOperations.OfType<IArgumentOperation>()
                from origin in flow.ReachingDefinitions(argument.Value, Copied)
                from encoded in origin switch {
                    IInvocationOperation call when IsOneOf(call.TargetMethod, encoders) => [call],
                    { Type: var type } when Streamed(type) => Prior(decoder, origin, flow),
                    _ => [],
                }
                where Png(encoded)
                select encoded).FirstOrDefault();
        return Reading(host, encoders.IsEmpty ? [] : decoders, (found, analysis)
            => found is not IMethodReferenceOperation && TargetSymbol(found) is IMethodSymbol decoder
                && Encoder(found, host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken)) is { } encoder
                    ? (found.Syntax.GetLocation(), DisplayName(encoder.TargetMethod), $"copy the pixels between the rasters in place of `{DisplayName(decoder)}`", [])
                    : null);
    }

    // --- [QUANTITIES]

    private static AnalyzerAction.MemberReference Quantities(CompilationStart host) {
        IPropertySymbol? value = host.Members("P:UnitsNet.IQuantity.Value").OfType<IPropertySymbol>().FirstOrDefault();
        ImmutableDictionary<ISymbol, IMethodSymbol> projections = (
            from pair in new[] {
                (Owner: host.Type("T:UnitsNet.QuantityExtensions"), Convert: "ToUnit", Read: "As"),
                (Owner: host.Type("T:UnitsNet.UnitConverter"), Convert: "ConvertToUnit", Read: "ConvertValue"),
            }.Concat(
                from type in value?.ContainingNamespace.GetTypeMembers() ?? []
                where type is { IsReadOnly: true, IsValueType: true } && InAssemblyOf(type, value?.ContainingType)
                select (Owner: (INamedTypeSymbol?)type, Convert: "ToUnit", Read: "As"))
            from convert in GetMethods(pair.Owner, pair.Convert)
            where convert.ReturnType is ITypeParameterSymbol { Ordinal: 0, DeclaringMethod: not null } || IsSame(convert.ReturnType, pair.Owner)
            from read in GetMethods(pair.Owner, pair.Read)
            where read.IsStatic == convert.IsStatic && read.Arity == convert.Arity && read.Parameters.Length == convert.Parameters.Length
                && (read.IsGenericMethod ? read.Construct([.. convert.TypeArguments]) : read).Parameters.Zip(convert.Parameters, static (left, right)
                    => left.RefKind == right.RefKind && SymbolEqualityComparer.Default.Equals(left.Type, right.Type)).All(static matches => matches)
            select (Convert: (ISymbol)convert, Read: read))
            .ToImmutableDictionary(static row => row.Convert, static row => row.Read, SymbolEqualityComparer.Default);
        bool Scalar(IPropertyReferenceOperation? part)
            => part is { Property: { ContainingType: { IsReadOnly: true, IsValueType: true } quantity } property } && value is not null
            && InAssemblyOf(quantity, value.ContainingType) && string.Equals(property.Name, value.Name, StringComparison.Ordinal);

        return Reading(host, [.. projections.Keys], (found, _) => {
            if (found is not IInvocationOperation call || Receiver(call) is not { } receiver
                || !(call.Instance is null || IsSame(SkipConversions(receiver).Type, call.TargetMethod.ContainingType))
                || !projections.TryGetValue(OriginalDeclaration(call.TargetMethod), out IMethodSymbol? projection)
                || Usages(call) is not [var first, ..] reads || !reads.All(read => Scalar(AccessedProperty(read))) || AccessedProperty(first) is not { Property: var scalar } part) return null;

            ImmutableArray<IArgumentOperation> given = [.. call.Arguments.Where(argument => argument.Value != receiver && argument.ArgumentKind is ArgumentKind.Explicit)];
            int shift = call.Instance is null ? 1 : 0;
            IMethodSymbol member = GetMethods(scalar.ContainingType, projection.Name).FirstOrDefault(method => !method.IsStatic && method.Parameters.Length == given.Length
                && SymbolEqualityComparer.Default.Equals(method.ReturnType, scalar.Type)
                && given.All(argument => argument.Parameter is { Ordinal: var ordinal } && ordinal >= shift && ordinal - shift < method.Parameters.Length
                    && SymbolEqualityComparer.Default.Equals(method.Parameters[ordinal - shift].Type, argument.Value.Type))) ?? projection;
            return !SymbolEqualityComparer.Default.Equals(member.ReturnType, scalar.Type) ? null : (
                first == call ? part.Syntax.GetLocation() : NameLocation(call), call.TargetMethod.Name, $"read the number with `{member.Name}`",
                first == call ? [Edits.Replace(part.Syntax, $"{receiver}.{member}({given:,})")] : []);
        });
    }

    // --- [SEQUENCES]

    private static AnalyzerAction.MemberReference Windows(CompilationStart host) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        INamedTypeSymbol? super = host.Type("T:SuperLinq.SuperEnumerable");
        INamedTypeSymbol? enumerable = host.Type(typeof(Enumerable));
        INamedTypeSymbol? immutable = host.Type(typeof(ImmutableArray<>));
        ImmutableArray<IMethodSymbol> complete = GetMethods(super, "Window");
        ImmutableArray<IMethodSymbol> windows = [.. complete, .. GetMethods(super, "WindowLeft", "WindowRight")];
        ImmutableArray<(IMethodSymbol Window, IMethodSymbol Projection)> projections = [
            .. from window in windows
               where InAssemblyOf(window, super) && window is { Arity: 1, Parameters: [_, { Type.SpecialType: SpecialType.System_Int32 }] }
               from projected in windows
               where string.Equals(projected.Name, window.Name, StringComparison.Ordinal)
                   && projected is { Arity: 2, Parameters: [_, { Type.SpecialType: SpecialType.System_Int32 }, { Type.TypeKind: TypeKind.Delegate }] }
               select (window, projected),
        ];
        IPropertySymbol? item = host.Type(typeof(IList<>))?.GetMembers().OfType<IPropertySymbol>().SingleOrDefault(static property => property.IsIndexer);
        ImmutableArray<IMethodSymbol> views = [.. GetMethods(package.Seq, "AsIterable", "AsEnumerable"), .. GetMethods(enumerable, nameof(Enumerable.AsEnumerable))];
        ImmutableArray<IMethodSymbol> owned = [
            .. GetMethods(enumerable, nameof(Enumerable.ToArray), nameof(Enumerable.ToList)), .. GetMethods(host.Type(typeof(ImmutableArray)), nameof(ImmutableArray.ToImmutableArray)),
        ];
        ImmutableArray<IMethodSymbol> select = GetMethods(enumerable, nameof(Enumerable.Select));
        ImmutableArray<IMethodSymbol> toSeq = GetMethods(package.Prelude, "toSeq");
        IMethodSymbol? strict = GetMethods(package.Seq, "Strict").SingleOrDefault(static method => method.Parameters.IsEmpty);

        bool Stable(IOperation value)
            => SkipConversions(value) switch {
                IInvocationOperation call when IsSame(call.TargetMethod, strict) => true,
                IInvocationOperation view when IsOneOf(view.TargetMethod, views) && Receiver(view) is { } source => Stable(source),
                { Type: IArrayTypeSymbol { IsSZArray: true } } => true,
                ICollectionExpressionOperation created when IsSame(created.Type, package.Seq) => true,
                var held => IsSame(held.Type, immutable),
            };

        bool Projected(IOperation operation, IParameterSymbol window, int size)
            => operation switch {
                IParameterReferenceOperation reference => !IsSame(reference.Parameter, window)
                    || (reference.Parent is IPropertyReferenceOperation property && property.Instance == reference && IsSame(property.Property, item)),
                IPropertyReferenceOperation {
                    Instance: IParameterReferenceOperation reference,
                    Arguments: [{ Value.ConstantValue: { HasValue: true, Value: int index } }],
                } property
                    => IsSame(reference.Parameter, window) && IsSame(property.Property, item) && index >= 0 && index < size,
                IBinaryOperation binary => binary.OperatorMethod is null,
                IUnaryOperation unary => unary.OperatorMethod is null,
                IConversionOperation conversion => conversion.OperatorMethod is null,
                IFieldReferenceOperation field => field.Field.IsConst || field.Field.ContainingType.IsTupleType,
                ILocalReferenceOperation or ITupleOperation or ILiteralOperation or IArgumentOperation or IParenthesizedOperation => true,
                _ => false,
            };

        bool Consumed(IInvocationOperation projected)
            => ExplicitParent(projected) switch {
                ISpreadOperation { Parent: ICollectionExpressionOperation } => true,
                IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation next } => IsOneOf(next.TargetMethod, owned)
                    || (IsOneOf(next.TargetMethod, toSeq) && ExplicitParent(next) is IInvocationOperation { Instance: { } instance } force
                        && SkipConversions(instance) == next && IsSame(force.TargetMethod, strict)),
                _ => false,
            };

        return Reading(host, [.. projections.Select(static pair => pair.Window)], (found, _)
            => found is IInvocationOperation call
                && projections.First(pair => IsSame(pair.Window, call.TargetMethod)) is var (kind, projection)
                && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 1) is { Value.ConstantValue: { HasValue: true, Value: int size and > 0 } } width
                && Argument(call, ordinal: 0) is { } source && Stable(source)
                && ExplicitParent(call) is IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation projected }
                && IsOneOf(projected.TargetMethod, select)
                && projected.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 1) is { } selector
                && Lambda(selector.Value) is { Symbol.Parameters: [var window], Body.Operations: [IReturnOperation { ReturnedValue: { } value }] }
                && (IsOneOf(kind, complete) ? size : 1) is var guaranteed
                && value.DescendantsAndSelf().All(operation => Projected(operation, window, guaranteed))
                && Consumed(projected)
                    ? (NameLocation(call), call.TargetMethod.Name, $"pass the projection to the `{projection.Name}` overload that reuses one buffer",
                        [Edits.Replace(projected.Syntax, $"{source}.{projection}({(width, projection.Parameters[1])}, {(selector, projection.Parameters[2])})")])
                    : null);
    }
}
