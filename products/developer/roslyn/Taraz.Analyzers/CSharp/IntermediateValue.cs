using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Analyzers.LanguageExt;

namespace Taraz.Analyzers.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class GraphPartitionRule() : CompilationStartAnalyzer(Descriptors.GraphPartition) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? graph = host.Type("T:QuikGraph.UndirectedGraph`2");
        INamedTypeSymbol? edge = host.Type("T:QuikGraph.SUndirectedEdge`1");
        ImmutableArray<ISymbol> vertices = host.Members("O:QuikGraph.UndirectedGraph`2.AddVertex", "O:QuikGraph.UndirectedGraph`2.AddVertexRange");
        ImmutableArray<ISymbol> edges = host.Members("O:QuikGraph.UndirectedGraph`2.AddEdge", "O:QuikGraph.UndirectedGraph`2.AddEdgeRange");
        return graph is null || edge is null || host.Type("T:QuikGraph.Collections.ForestDisjointSet`1") is null
            ? []
            : [new AnalyzerAction.MemberReference(host.Members("O:QuikGraph.Algorithms.AlgorithmExtensions.ConnectedComponents"), (found, analysis) => {
                if (found is IInvocationOperation call && Receiver(call) is { } receiver
                    && Stripped(receiver) is ILocalReferenceOperation { Local: { Type: INamedTypeSymbol { TypeArguments: [_, var carried] } built } local } read
                    && Same(built, graph) && Same(carried, edge)
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(read)
                        is [IObjectCreationOperation { Arguments.IsEmpty: true, Initializer: null, Type: var made }]
                    && SymbolEqualityComparer.Default.Equals(made, built)
                    && Ancestor<IBlockOperation>(call, static _ => true) is { } block
                    && Populated(read, call, block, vertices, edges))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.GraphPartition, read.Syntax.GetLocation(), local.Name));
            })];
    }

    private static bool Populated(ILocalReferenceOperation read, IInvocationOperation partition,
        IBlockOperation block, ImmutableArray<ISymbol> vertices, ImmutableArray<ISymbol> edges)
        => References(partition, read.Local).Where(held => held != read)
                .Select(held => Consumer(held) is IInvocationOperation { Instance: { } receiver, TargetMethod: var method } call && Stripped(receiver) == held
                    && (call.Parent is ISimpleAssignmentOperation { Target: IDiscardOperation } discard
                        ? discard.Parent : call.Parent) is IExpressionStatementOperation { Parent: var scope }
                    && scope == block && Extent(held) == Extent(partition) && call.Syntax.SpanStart < partition.Syntax.SpanStart
                        ? method
                        : null)
                .ToImmutableArray() is [{ } first, ..] population
            && Among(first, vertices) && population.Any(method => Among(method, edges)) && population.All(method => Among(method, vertices) || Among(method, edges));
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DerivativeElementRule() : CompilationStartAnalyzer(Descriptors.DerivativeElement) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? package = host.Type("T:HyperJet.DDScalar");
        ImmutableDictionary<ISymbol, (int Size, IMethodSymbol Direct)> extracts = (
            from type in package?.ContainingNamespace.GetTypeMembers() ?? []
            where InAssemblyOf(type, package) && type.IsValueType && type.TypeParameters.Length is 1
            from size in type.GetMembers("Size").OfType<IFieldSymbol>().Where(static field => field.IsConst).Select(static field => field.ConstantValue).OfType<int>()
            where size > 0
            let scalar = type.TypeParameters[0]
            from form in new[] { (Extract: "GetGradient", Read: "G", Rank: 1), (Extract: "GetHessian", Read: "H", Rank: 2) }
            from read in Members(type, form.Read)
            where read.IsReadOnly && Same(read.ReturnType, scalar) && read.Parameters.Length == form.Rank
                && read.Parameters.All(static parameter => parameter.Type.SpecialType is SpecialType.System_Int32 && parameter.RefKind is RefKind.None)
            from extract in Members(type, form.Extract)
            where extract.IsReadOnly && extract.Parameters.IsEmpty && extract.ReturnType is IArrayTypeSymbol { Rank: var rank, ElementType: var element }
                && rank == form.Rank && Same(element, scalar)
            select (Extract: (ISymbol)extract, Site: (Size: size, Direct: read)))
            .ToImmutableDictionary(static row => row.Extract, static row => row.Site, SymbolEqualityComparer.Default);
        return [
            new AnalyzerAction.MemberReference([.. extracts.Keys], (found, analysis) => {
                if (found is IInvocationOperation { Instance: { } held, Parent: IArrayElementReferenceOperation indexed, SemanticModel: { } model } call
                    && indexed.ArrayReference == call
                    && extracts.TryGetValue(Declaration(call.TargetMethod), out (int Size, IMethodSymbol Direct) extract)
                    && indexed.Indices.Length == extract.Direct.Parameters.Length
                    && indexed.Indices.All(index => index.ConstantValue is { HasValue: true, Value: int at } && at >= 0 && at < extract.Size)
                    && !Written(indexed)
                    && Chain(indexed.Syntax.Parent, static parent => parent is ParenthesizedExpressionSyntax ? parent.Parent : null).LastOrDefault() is not RefExpressionSyntax
                    && Consumer(indexed) is not (IAddressOfOperation or IArgumentOperation { Parameter.RefKind: not RefKind.None })
                    && !Quoted(indexed, host))
                    analysis.ReportDiagnostic(Descriptors.DerivativeElement.With(
                        indexed.Syntax.GetLocation(), model, [Edits.Replace(indexed.Syntax, $"{held}.{extract.Direct}({indexed.Indices:,})")],
                        analysis.CancellationToken, extract.Direct.Name));
            }),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SvdVectorsRule() : CompilationStartAnalyzer(Descriptors.SvdVectors) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? package = host.Type("T:MathNet.Numerics.LinearAlgebra.Matrix`1");
        ImmutableArray<ISymbol> spectrum = host.Members(
            "P:MathNet.Numerics.LinearAlgebra.Factorization.Svd`1.S",
            "P:MathNet.Numerics.LinearAlgebra.Factorization.Svd`1.Rank",
            "P:MathNet.Numerics.LinearAlgebra.Factorization.Svd`1.L2Norm",
            "P:MathNet.Numerics.LinearAlgebra.Factorization.Svd`1.ConditionNumber");
        ImmutableArray<INamedTypeSymbol> queries = [.. new[] { host.Type(typeof(Enumerable)), host.Table(static held => new LanguageExtSymbols(held)).Fin }
            .OfType<INamedTypeSymbol>()];
        bool UsesSpectrum(IOperation value)
            => Chain(value,
                    static held => held.Parent is IConversionOperation { Conversion.IsIdentity: true, OperatorMethod: null } or IParenthesizedOperation ? held.Parent : null)
                    .Last() is var provided
                && provided.Parent switch {
                    IPropertyReferenceOperation property
                        => property.Instance == provided && Overridden(property.Property).Any(member => Among(member, spectrum)) && !Quoted(value, host),
                    IConditionalAccessOperation { Operation: var input, WhenNotNull: IPropertyReferenceOperation property }
                        => input == provided && Overridden(property.Property).Any(member => Among(member, spectrum)) && !Quoted(value, host),
                    _ => false,
                };
        bool LocalOnly(IInvocationOperation call, ILocalSymbol local)
            => References(call, local).Where(static read => !Inside<INameOfOperation>(read)).ToImmutableArray() is { IsEmpty: false } reads
            && reads.All(UsesSpectrum);
        bool QueryOnly(IInvocationOperation call, SemanticModel model, CancellationToken token)
            => call.Syntax.Parent is LetClauseSyntax let
            && let.FirstAncestorOrSelf<QueryExpressionSyntax>() is { } query
            && model.GetDeclaredSymbol(let, token) is IRangeVariableSymbol range
            && model.GetOperation(query, token) is ITranslatedQueryOperation { Operation: IInvocationOperation first }
            && Chain(first, static step => Receiver(step) is { } receiver && Stripped(receiver) is IInvocationOperation { IsImplicit: true } previous ? previous : null)
                .All(step => Among(step.TargetMethod.ContainingType, queries))
            && query.DescendantNodes().OfType<IdentifierNameSyntax>()
                .Where(name => string.Equals(name.Identifier.ValueText, range.Name, StringComparison.Ordinal) && Same(model.GetSymbolInfo(name, token).Symbol, range))
                .ToImmutableArray() is { IsEmpty: false } reads
            && reads.All(name => name.Parent is MemberAccessExpressionSyntax { Expression: var subject } access && subject == name
                && model.GetOperation(access, token) is IPropertyReferenceOperation property
                && Overridden(property.Property).Any(member => Among(member, spectrum)) && !Quoted(property, host));
        return [
            new AnalyzerAction.MemberReference(host.Members("M:MathNet.Numerics.LinearAlgebra.Matrix`1.Svd(System.Boolean)"), (found, analysis) => {
                if (found is IInvocationOperation {
                        Arguments: [{ Value: { ConstantValue: { HasValue: true, Value: true } } vectors } supplied], SemanticModel: { } model,
                    } call
                    && InAssemblyOf(call.TargetMethod, package)
                    && !Quoted(call, host)
                    && (UsesSpectrum(call)
                        || (call.Parent is IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol: { RefKind: RefKind.None } local } }
                            && LocalOnly(call, local))
                        || QueryOnly(call, model, analysis.CancellationToken)))
                    analysis.ReportDiagnostic(Descriptors.SvdVectors.With(
                        Named(call), model, supplied.ArgumentKind is ArgumentKind.Explicit ? [Edits.Replace(vectors.Syntax, $"false")] : [], analysis.CancellationToken));
            }),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CoalescedStreamRule() : CompilationStartAnalyzer(Descriptors.CoalescedStream) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? pooled = host.Type("T:Microsoft.IO.RecyclableMemoryStream");
        INamedTypeSymbol? index = host.Type("T:System.Index");
        ImmutableArray<ISymbol> buffers = host.Members("M:Microsoft.IO.RecyclableMemoryStream.GetBuffer");
        IMethodSymbol? sequence = host.Members("M:Microsoft.IO.RecyclableMemoryStream.GetReadOnlySequence").OfType<IMethodSymbol>().FirstOrDefault();
        IMethodSymbol? copied = host.Members("O:System.Buffers.BuffersExtensions.ToArray").OfType<IMethodSymbol>().FirstOrDefault();
        RuntimeSymbols runtime = host.Table(static held => new RuntimeSymbols(held));
        ImmutableArray<ISymbol> hashes = host.Members(
            "O:System.IO.Hashing.XxHash32.HashToUInt32", "O:System.IO.Hashing.XxHash64.HashToUInt64", "O:System.IO.Hashing.XxHash3.HashToUInt64",
            "O:System.IO.Hashing.XxHash128.HashToUInt128", "O:System.IO.Hashing.Crc32.HashToUInt32", "O:System.IO.Hashing.Crc64.HashToUInt64");
        string? Replacement(IInvocationOperation buffer, ISymbol stream)
            => buffer.Parent switch {
                var slice when slice switch {
                    IImplicitIndexerReferenceOperation indexed => indexed.Argument,
                    IArrayElementReferenceOperation { Indices: [var argument] } => argument,
                    _ => null,
                } is IRangeOperation range && (range.LeftOperand is null || Stripped(range.LeftOperand).ConstantValue.Value is 0
                        || (range.LeftOperand is IConversionOperation { OperatorMethod.ContainingType: var owner, Operand.ConstantValue.Value: 0 } && Same(owner, index)))
                    && range.RightOperand is { } end && LengthOf(end, stream, pooled, index) => "copy into the final array once",
                _ => Ancestor<IInvocationOperation>(buffer, call => Among(call.TargetMethod, runtime.Spans)) is { Arguments.Length: 3 } span
                    && Receiver(span) is { } array && Stripped(array) == buffer
                    && Argument(span, ordinal: 1)?.ConstantValue.Value is 0
                    && Argument(span, ordinal: 2) is { } length && LengthOf(length, stream, pooled, index)
                    && Ancestor<IArgumentOperation>(span, static _ => true) is { Parent: IInvocationOperation hash, Parameter.Ordinal: 0 } input
                    && Among(hash.TargetMethod, hashes)
                    && Chain(span.Parent, static parent => parent.Parent).TakeWhile(parent => parent != input)
                        .All(static parent => parent is IConversionOperation { IsImplicit: true } or IParenthesizedOperation)
                        ? "hash each segment"
                        : null,
            };
        return buffers.IsEmpty || sequence is null ? [] : [
            new AnalyzerAction.MemberReference(buffers, (operation, analysis) => {
                if (operation is IInvocationOperation { Instance: { } instance, SemanticModel: { } model } buffer && StableStream(instance) is { } stream
                    && !Quoted(buffer, host) && Replacement(buffer, stream) is { } replacement)
                    analysis.ReportDiagnostic(Descriptors.CoalescedStream.With(
                        buffer.Syntax.GetLocation(), model,
                        buffer.Parent is IImplicitIndexerReferenceOperation or IArrayElementReferenceOperation && copied is not null
                            ? [Edits.Replace(buffer.Parent.Syntax, $"{instance}.{sequence}().{copied}()")]
                            : [],
                        analysis.CancellationToken, replacement));
            }),
        ];
    }

    private static bool LengthOf(IOperation operation, ISymbol stream, INamedTypeSymbol? pooled, INamedTypeSymbol? index)
        => Chain(operation, held => held switch {
            IConversionOperation { OperatorMethod: null, Type.SpecialType: SpecialType.System_Int32 } conversion => conversion.Operand,
            IConversionOperation { IsImplicit: true, OperatorMethod: { } member } conversion when Same(member.ContainingType, index) => conversion.Operand,
            IParenthesizedOperation parens => parens.Operand,
            _ => null,
        }).Last() is IPropertyReferenceOperation { Property.Name: nameof(Stream.Length), Instance: { } receiver } end
            && Same(end.Property.ContainingType, pooled) && Same(StableStream(receiver), stream);

    private static ISymbol? StableStream(IOperation instance)
        => Stripped(instance) switch {
            ILocalReferenceOperation { Local.RefKind: RefKind.None } local => local.Local,
            IParameterReferenceOperation { Parameter.RefKind: RefKind.None } parameter => parameter.Parameter,
            IFieldReferenceOperation {
                Field: { IsReadOnly: true, RefKind: RefKind.None } field,
                Instance: null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance },
            } => field,
            _ => null,
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class EncodedHandoffRule() : CompilationStartAnalyzer(Descriptors.EncodedHandoff) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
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
                    || made.Parameters.Any(parameter => Same(parameter.Type, stream) || parameter.Type is IArrayTypeSymbol { ElementType.SpecialType: SpecialType.System_Byte })),
        ];
        ImmutableArray<ISymbol> copies = host.Members(
            $"O:{typeof(MemoryStream).FullName}.{nameof(MemoryStream.ToArray)}", $"O:{typeof(MemoryStream).FullName}.{nameof(MemoryStream.GetBuffer)}",
            "O:SkiaSharp.SKData.ToArray", "O:SkiaSharp.SKData.AsSpan", "O:SkiaSharp.SKData.AsStream");
        ImmutableArray<IMethodSymbol> writes = Members(
            stream, nameof(Stream.SetLength), nameof(Stream.Write), nameof(Stream.WriteByte), nameof(Stream.WriteAsync), nameof(Stream.BeginWrite));
        ImmutableArray<IMethodSymbol> copiesTo = Members(stream, nameof(Stream.CopyTo), nameof(Stream.CopyToAsync));
        bool Streamed(ITypeSymbol? type) => stream is not null && Derives(type, stream);
        bool Chosen(IOperation value, ISymbol format)
            => format is IFieldSymbol { HasConstantValue: true } field && value.ConstantValue is { HasValue: true } supplied
                ? Equals(supplied.Value, field.ConstantValue)
                : Stripped(value) is IMemberReferenceOperation reference && Same(reference.Member, format);
        bool Png(IInvocationOperation call)
            => call.Arguments.Any(argument => argument.Parameter is { Type: var type }
                && (Same(type, options) || formats.Any(format => Same(type, format.ContainingType) && Chosen(argument.Value, format))));
        IOperation? Copied(IOperation held) => held is IInvocationOperation { Instance: { } source } call && Among(call.TargetMethod, copies) ? source : null;
        bool Carries(IOperation input, IOperation observed, DataFlow flow)
            => flow.ReachingDefinitions(input).Any(origin => origin == observed
                || (origin is IParameterReferenceOperation sent && observed is IParameterReferenceOperation read && Same(sent.Parameter, read.Parameter)));
        bool Encodes(IInvocationOperation prior, IOperation observed, DataFlow flow)
            => Among(prior.TargetMethod, encoders) && prior.Arguments.Any(output => Streamed(output.Parameter?.Type) && Carries(output.Value, observed, flow));
        bool Overwrites(IInvocationOperation prior, IOperation observed, DataFlow flow)
            => (prior.Instance is { } target && Overridden(prior.TargetMethod).Any(method => Among(method, writes)) && Carries(target, observed, flow))
            || (Overridden(prior.TargetMethod).Any(method => Among(method, copiesTo)) && Argument(prior, 0) is { } destination && Carries(destination, observed, flow));
        IEnumerable<IInvocationOperation> Prior(IOperation decoder, IOperation observed, DataFlow flow)
            => flow.Before(decoder, held => held is IInvocationOperation prior && (Encodes(prior, observed, flow) || Overwrites(prior, observed, flow))).Nearest
                .OfType<IInvocationOperation>().Where(prior => Encodes(prior, observed, flow));
        IInvocationOperation? Encoder(IOperation decoder, DataFlow flow)
            => (from argument in decoder.ChildOperations.OfType<IArgumentOperation>()
                from origin in flow.ReachingDefinitions(argument.Value, Copied)
                from encoded in origin switch {
                    IInvocationOperation call when Among(call.TargetMethod, encoders) => [call],
                    { Type: var type } when Streamed(type) => Prior(decoder, origin, flow),
                    _ => [],
                }
                where Png(encoded)
                select encoded).FirstOrDefault();
        return encoders.IsEmpty || decoders.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference(decoders, (operation, analysis) => {
                if (operation is not IMethodReferenceOperation && Target(operation) is IMethodSymbol decoder
                    && Encoder(operation, host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken)) is { } encoder)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.EncodedHandoff, operation.Syntax.GetLocation(), Label(decoder), Label(encoder.TargetMethod)));
            }),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class QuantityProjectionRule() : CompilationStartAnalyzer(Descriptors.QuantityProjection) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? converter = host.Type("T:UnitsNet.UnitConverter");
        INamedTypeSymbol? extensions = host.Type("T:UnitsNet.QuantityExtensions");
        IPropertySymbol? value = host.Members("P:UnitsNet.IQuantity.Value").OfType<IPropertySymbol>().FirstOrDefault();
        ImmutableDictionary<ISymbol, IMethodSymbol> projections = (
            from pair in new[] {
                (Owner: extensions, Convert: "ToUnit", Read: "As"),
                (Owner: converter, Convert: "ConvertToUnit", Read: "ConvertValue"),
            }
            from convert in Members(pair.Owner, pair.Convert)
            where convert.IsGenericMethod && convert.ReturnType is ITypeParameterSymbol { Ordinal: 0 }
            from read in Members(pair.Owner, pair.Read)
            where read.IsStatic == convert.IsStatic && read.Arity == convert.Arity && read.Parameters.Length == convert.Parameters.Length
                && SymbolEqualityComparer.Default.Equals(read.ReturnType, value?.Type)
                && read.Construct([.. convert.TypeArguments]).Parameters.Zip(convert.Parameters, static (left, right)
                    => left.RefKind == right.RefKind && SymbolEqualityComparer.Default.Equals(left.Type, right.Type)).All(static matches => matches)
            select (Convert: (ISymbol)convert, Read: read))
            .ToImmutableDictionary(static row => row.Convert, static row => row.Read, SymbolEqualityComparer.Default);
        return [new AnalyzerAction.MemberReference([.. projections.Keys], (found, analysis) => {
            if (found is IInvocationOperation {
                Parent: IPropertyReferenceOperation { Property: { ContainingType: { IsReadOnly: true, IsValueType: true } quantity } property } reference, SemanticModel: { } model,
            } call
                && value is not null && InAssemblyOf(quantity, value.ContainingType) && Same(property, quantity.FindImplementationForInterfaceMember(value))
                && projections.TryGetValue(Declaration(call.TargetMethod), out IMethodSymbol? projection)
                && Receiver(call) is { } receiver && (call.Instance is null || Same(Stripped(receiver).Type, converter))
                && !Quoted(reference, host)) {
                ImmutableArray<IArgumentOperation> given = [.. call.Arguments.Where(argument => argument.Value != receiver && argument.ArgumentKind is ArgumentKind.Explicit)];
                IMethodSymbol member = Members(quantity, projection.Name).FirstOrDefault(method => !method.IsStatic && method.Parameters.Length == given.Length
                    && SymbolEqualityComparer.Default.Equals(method.ReturnType, value.Type)
                    && given.All(argument => argument.Parameter is { Ordinal: > 0 and var ordinal } && ordinal <= method.Parameters.Length
                        && SymbolEqualityComparer.Default.Equals(method.Parameters[ordinal - 1].Type, argument.Value.Type))) ?? projection;
                analysis.ReportDiagnostic(Descriptors.QuantityProjection.With(
                    reference.Syntax.GetLocation(), model, [Edits.Replace(reference.Syntax, $"{receiver}.{member}({given:,})")], analysis.CancellationToken, member.Name));
            }
        })];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class WindowProjectionRule() : CompilationStartAnalyzer(Descriptors.WindowProjection) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        INamedTypeSymbol? super = host.Type("T:SuperLinq.SuperEnumerable");
        INamedTypeSymbol? enumerable = host.Type(typeof(Enumerable));
        INamedTypeSymbol? immutable = host.Type(typeof(ImmutableArray<>));
        ImmutableArray<IMethodSymbol> complete = Members(super, "Window");
        ImmutableArray<IMethodSymbol> windows = [.. complete, .. Members(super, "WindowLeft", "WindowRight")];
        ImmutableArray<(IMethodSymbol Window, IMethodSymbol Projection)> projections = [
            .. from window in windows
               where InAssemblyOf(window, super) && window is { Arity: 1, Parameters: [_, { Type.SpecialType: SpecialType.System_Int32 }] }
               from projected in windows
               where string.Equals(projected.Name, window.Name, StringComparison.Ordinal)
                   && projected is { Arity: 2, Parameters: [_, { Type.SpecialType: SpecialType.System_Int32 }, { Type.TypeKind: TypeKind.Delegate }] }
               select (window, projected),
        ];
        IPropertySymbol? item = host.Type(typeof(IList<>))?.GetMembers().OfType<IPropertySymbol>().SingleOrDefault(static property => property.IsIndexer);
        ImmutableArray<IMethodSymbol> views = [.. Members(package.Seq, "AsIterable", "AsEnumerable"), .. Members(enumerable, nameof(Enumerable.AsEnumerable))];
        ImmutableArray<IMethodSymbol> owned = [
            .. Members(enumerable, nameof(Enumerable.ToArray), nameof(Enumerable.ToList)), .. Members(host.Type(typeof(ImmutableArray)), nameof(ImmutableArray.ToImmutableArray)),
        ];
        ImmutableArray<IMethodSymbol> select = Members(enumerable, nameof(Enumerable.Select));
        ImmutableArray<IMethodSymbol> toSeq = Members(package.Prelude, "toSeq");
        IMethodSymbol? strict = Members(package.Seq, "Strict").SingleOrDefault(static method => method.Parameters.IsEmpty);

        bool Stable(IOperation value)
            => Stripped(value) switch {
                IInvocationOperation call when Same(call.TargetMethod, strict) => true,
                IInvocationOperation view when Among(view.TargetMethod, views) && Receiver(view) is { } source => Stable(source),
                { Type: IArrayTypeSymbol { IsSZArray: true } } => true,
                ICollectionExpressionOperation created when Same(created.Type, package.Seq) => true,
                var held => Same(held.Type, immutable),
            };

        bool Projected(IOperation operation, IParameterSymbol window, int size)
            => operation switch {
                IParameterReferenceOperation reference => !Same(reference.Parameter, window)
                    || (reference.Parent is IPropertyReferenceOperation property && property.Instance == reference && Same(property.Property, item)),
                IPropertyReferenceOperation {
                    Instance: IParameterReferenceOperation reference,
                    Arguments: [{ Value.ConstantValue: { HasValue: true, Value: int index } }]
                } property
                    => Same(reference.Parameter, window) && Same(property.Property, item) && index >= 0 && index < size,
                IBinaryOperation binary => binary.OperatorMethod is null,
                IUnaryOperation unary => unary.OperatorMethod is null,
                IConversionOperation conversion => conversion.OperatorMethod is null,
                IFieldReferenceOperation field => field.Field.IsConst || field.Field.ContainingType.IsTupleType,
                ILocalReferenceOperation or ITupleOperation or ILiteralOperation or IArgumentOperation or IParenthesizedOperation => true,
                _ => false,
            };

        bool Consumed(IInvocationOperation projected)
            => Consumer(projected) switch {
                ISpreadOperation { Parent: ICollectionExpressionOperation } => true,
                IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation next } => Among(next.TargetMethod, owned)
                    || (Among(next.TargetMethod, toSeq) && Consumer(next) is IInvocationOperation { Instance: { } instance } force
                        && Stripped(instance) == next && Same(force.TargetMethod, strict)),
                _ => false,
            };

        return projections.Select(pair => new AnalyzerAction.MemberReference([pair.Window], (found, analysis) => {
            if (found is IInvocationOperation { SemanticModel: { } model } call
                && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 1) is { Value.ConstantValue: { HasValue: true, Value: int size and > 0 } } width
                && Argument(call, ordinal: 0) is { } source && Stable(source)
                && Consumer(call) is IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation projected }
                && Among(projected.TargetMethod, select)
                && projected.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 1) is { } selector
                && Lambda(selector.Value) is { Symbol.Parameters: [var window], Body.Operations: [IReturnOperation { ReturnedValue: { } value }] }
                && (Among(pair.Window, complete) ? size : 1) is var guaranteed
                && value.DescendantsAndSelf().All(operation => Projected(operation, window, guaranteed))
                && Consumed(projected)
                && !Quoted(call, host))
                analysis.ReportDiagnostic(Descriptors.WindowProjection.With(
                    Named(call), model,
                    [Edits.Replace(projected.Syntax, $"{source}.{pair.Projection}({(width, pair.Projection.Parameters[1])}, {(selector, pair.Projection.Parameters[2])})")],
                    analysis.CancellationToken));
        }));
    }
}
