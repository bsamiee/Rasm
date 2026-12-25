import { Buffer } from 'node:buffer';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import type { PdfStandard } from '@myriaddreamin/typst-ts-node-compiler';
import { DateTime, Effect, Function, Option, Record, Schema, String, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Standard } from '#/conformance/standard';
import { PdfDocument } from '#/document';
import { PdfError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePdfStandard = Function.memoize((standards: typeof PdfStandard) => Schema.decodeUnknownOption(Schema.Enum(standards)));

const buffer = (bytes: Uint8Array) => Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength);

const typeset = Effect.fn('typeset')(
    function* (
        source: { readonly main: string; readonly inputs?: Readonly<Record<string, string>>; readonly files?: Readonly<Record<string, Uint8Array>>; readonly fonts?: readonly Uint8Array[] },
        options: { readonly standard?: Standard; readonly tagged?: true } | { readonly standard?: Exclude<Standard, `${number}a` | `ua${number}`>; readonly tagged: false } = {},
    ) {
        const typst = yield* Effect.tryPromise({ try: () => import('@myriaddreamin/typst-ts-node-compiler'), catch: PdfError.from({ _tag: 'Unavailable' }, '@myriaddreamin/typst-ts-node-compiler') });
        const target = yield* Option.fromUndefinedOr(options.standard).pipe(
            Option.map(
                Effect.fnUntraced(function* (standard) {
                    const designation = Standard.designation(standard);
                    const { family, part, conformance } = Standard.attributes[standard];
                    const pdfStandard = yield* Effect.fromOption(decodePdfStandard(typst.PdfStandard)(`${String.toLowerCase(family)}-${part}${Option.getOrElse(conformance, () => '')}`), () => PdfError.of({ _tag: 'Unsupported', engine: 'typst' }, designation));
                    return { designation, pdfStandard };
                }),
            ),
            Effect.transposeOption,
        );
        const workspace = join(tmpdir(), SecureRandom.uuidV7Unsafe());
        const compiler = yield* Effect.acquireRelease(Effect.try({ try: () => typst.NodeCompiler.create({ workspace, fontArgs: [{ fontBlobs: (source.fonts ?? []).map(buffer) }] }), catch: PdfError.from({ _tag: 'Failed', engine: 'typst' }, 'Typst compiler') }), (created) => Effect.sync(() => created.evictCache(10)));
        yield* Effect.forEach(Record.toEntries(source.files ?? {}), ([path, bytes]) => Effect.try({ try: () => compiler.mapShadow(join(workspace, path), buffer(bytes)), catch: PdfError.from({ _tag: 'Failed', engine: 'typst' }, path) }), { discard: true });
        const compiled = yield* Effect.try({ try: () => compiler.compile({ mainFileContent: source.main, ...Struct.pick(source, ['inputs']) }), catch: PdfError.from({ _tag: 'Failed', engine: 'typst' }, 'Typst source') });
        yield* Option.fromNullOr(compiled.takeWarnings()).pipe(
            Option.map((warnings) => Effect.logWarning('Typst source').pipe(Effect.annotateLogs({ warnings: compiler.fetchDiagnostics(warnings) }))),
            Effect.transposeOption,
        );
        const document = yield* Option.match(Option.fromNullOr(compiled.takeDiagnostics()), { onNone: () => Effect.orDie(Effect.fromNullishOr(compiled.result)), onSome: (diagnostics) => Effect.fail(PdfError.of({ _tag: 'Malformed' }, 'Typst source', compiler.fetchDiagnostics(diagnostics))) });
        const created = yield* DateTime.now;
        return yield* Effect.try({
            try: (): Uint8Array => compiler.pdf(document, { creationTimestamp: DateTime.toEpochSeconds(created), ...Struct.renameKeys(Struct.pick(options, ['tagged']), { tagged: 'pdfTags' }), ...Option.getOrUndefined(Option.map(target, Struct.pick(['pdfStandard']))) }),
            catch: Option.match(target, { onNone: () => PdfError.from({ _tag: 'Malformed' }, 'Typst source'), onSome: ({ designation }) => PdfError.from({ _tag: 'Nonconforming', engine: 'typst' }, designation) }),
        });
    },
    Effect.scoped,
    Effect.flatMap((bytes) => PdfDocument.open(bytes)),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { typeset };
