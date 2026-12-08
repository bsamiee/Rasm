import { Buffer } from 'node:buffer';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import type { PdfStandard } from '@myriaddreamin/typst-ts-node-compiler';
import { DateTime, Effect, Function, Option, Record, Schema, String, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Standard } from '#/conformance/standard';
import { PdfError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const spelling = Function.memoize((standards: typeof PdfStandard) => Schema.decodeUnknownOption(Schema.Enum(standards)));

const buffer = (bytes: Uint8Array) => Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength);

const pdf = Effect.fn('Typesetting.pdf')(function* (
    source: { readonly main: string; readonly inputs?: Readonly<Record<string, string>>; readonly files?: Readonly<Record<string, Uint8Array>>; readonly fonts?: readonly Uint8Array[] },
    options: { readonly standard?: typeof Standard.Type; readonly tagged?: true } | { readonly standard?: Exclude<typeof Standard.Type, `${number}a` | `ua${number}`>; readonly tagged: false } = {},
) {
    const typst = yield* Effect.tryPromise({ try: () => import('@myriaddreamin/typst-ts-node-compiler'), catch: PdfError.of({ _tag: 'Unavailable' }, '@myriaddreamin/typst-ts-node-compiler') });
    const requested = yield* Option.fromUndefinedOr(options.standard).pipe(
        Option.map(
            Effect.fnUntraced(function* (standard) {
                const designation = yield* Standard.designation(standard);
                const { family, part, conformance } = yield* Standard.facts(standard);
                const pdfStandard = yield* Option.match(spelling(typst.PdfStandard)(`${String.toLowerCase(family)}-${part}${Option.getOrElse(conformance, () => '')}`), {
                    onNone: () => PdfError.of({ _tag: 'Unsupported', engine: 'typst' }, designation)(),
                    onSome: Effect.succeed,
                });
                return { designation, pdfStandard };
            }),
        ),
        Effect.transposeOption,
    );
    const workspace = join(tmpdir(), SecureRandom.uuidV7Unsafe());
    const compiler = yield* Effect.acquireRelease(Effect.try({ try: () => typst.NodeCompiler.create({ workspace, fontArgs: [{ fontBlobs: (source.fonts ?? []).map(buffer) }] }), catch: PdfError.of({ _tag: 'Engine', engine: 'typst' }, 'Typst compiler') }), (created) => Effect.sync(() => created.evictCache(10)));
    yield* Effect.forEach(Record.toEntries(source.files ?? {}), ([path, bytes]) => Effect.try({ try: () => compiler.mapShadow(join(workspace, path), buffer(bytes)), catch: PdfError.of({ _tag: 'Engine', engine: 'typst' }, path) }), { discard: true });
    const compiled = yield* Effect.try({ try: () => compiler.compile({ mainFileContent: source.main, ...Struct.pick(source, ['inputs']) }), catch: PdfError.of({ _tag: 'Engine', engine: 'typst' }, 'Typst source') });
    yield* Option.fromNullOr(compiled.takeWarnings()).pipe(
        Option.map((warnings) => Effect.logWarning('Typst source', compiler.fetchDiagnostics(warnings))),
        Effect.transposeOption,
    );
    const document = yield* Option.match(Option.fromNullOr(compiled.takeDiagnostics()), {
        onNone: () => Effect.orDie(Effect.fromNullishOr(compiled.result)),
        onSome: (diagnostics) => PdfError.of({ _tag: 'Malformed' }, 'Typst source')(compiler.fetchDiagnostics(diagnostics)),
    });
    const created = yield* DateTime.now;
    return yield* Effect.try({
        try: (): Uint8Array =>
            compiler.pdf(document, {
                creationTimestamp: DateTime.toEpochSeconds(created),
                ...Struct.renameKeys(Struct.pick(options, ['tagged']), { tagged: 'pdfTags' }),
                ...requested.pipe(
                    Option.map(({ pdfStandard }) => ({ pdfStandard })),
                    Option.getOrUndefined,
                ),
            }),
        catch: requested.pipe(Option.match({ onNone: () => PdfError.of({ _tag: 'Malformed' }, 'Typst source'), onSome: ({ designation }) => PdfError.of({ _tag: 'Nonconforming', engine: 'typst' }, designation) })),
    });
}, Effect.scoped);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Typesetting = { pdf } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Typesetting };
