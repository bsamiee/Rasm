import 'core-js/modules/web.url.can-parse.js';
import { ObjectModelError } from '@rasm/object-model/errors';
import { HostObject } from '@rasm/object-model/host-object';
import type fs from 'adobe:fs';
import type uxp from 'adobe:uxp';
import type { File } from 'adobe:uxp';
import { Clock, Context, Effect, Function, Path, Random, Schema, SchemaGetter, Struct } from 'effect';
import { Url } from 'effect/http';
import { imageSize } from 'image-size';

// --- [VALUES] --------------------------------------------------------------------------

const BUNDLE = /(?<=\.app)(?:\/.*)?$|(?<=[^\/])$/v;

// --- [TYPES] ---------------------------------------------------------------------------

class UxpHost extends Context.Service<UxpHost, { readonly uxp: typeof uxp; readonly fs: typeof fs }>()('@rasm/uxp/host/UxpHost') {
    static readonly Entry = Schema.Struct({ isEntry: Schema.Literal(true), url: Schema.Union([Schema.String, Schema.URL]) });
    static readonly Application = UxpHost.Entry.mapFields(Struct.assign({ url: Schema.Union([Schema.URLFromString, Schema.URL]).pipe(Schema.decode({ decode: SchemaGetter.transform((url: URL) => Url.setPathname(url, url.pathname.replace(BUNDLE, '/'))), encode: SchemaGetter.passthrough() })) }));

    static readonly require = <S extends Schema.Top>(module: string, schema: S) => {
        const refusal = ObjectModelError.refused(`require('${module}')`);
        return Effect.suspend(() => decodeGlobalRequire(globalThis)).pipe(
            Effect.mapError(refusal),
            Effect.flatMap((host) => Effect.try({ try: (): unknown => host.require(module), catch: refusal })),
            Effect.flatMap(Schema.decodeUnknownEffect(schema)),
        );
    };
    static readonly application = Effect.gen(function* () {
        const [{ uxp }, path] = yield* Effect.all([UxpHost, Path.Path]);
        const { applicationPath } = yield* decodeHostApplication(uxp.host);
        return yield* path.toFileUrl(`${applicationPath}/`);
    });
    static readonly exists = (path: string) =>
        UxpHost.use(({ fs }) =>
            Effect.try({ try: () => fs.lstatSync(path), catch: ObjectModelError.refused(`stat of ${path}`) }).pipe(
                Effect.as(true),
                Effect.catchIf(({ cause }) => cause === -2, Function.constant(Effect.succeed(false))),
            ),
        );
    static readonly renderFile = Effect.fnUntraced(function* <E, R>(write: (file: File) => Effect.Effect<void, E, R>) {
        const { uxp, fs } = yield* UxpHost;
        const folder = yield* Effect.tryPromise({ try: () => uxp.storage.localFileSystem.getTemporaryFolder(), catch: ObjectModelError.refused('temporary folder') });
        const name = `${yield* uniqueName}.png`;
        const file = yield* Effect.acquireRelease(Effect.tryPromise({ try: () => folder.createFile(name, { overwrite: true }), catch: ObjectModelError.refused(`${name} in ${folder.nativePath}`) }), (entry) =>
            Effect.when(Effect.tryPromise({ try: () => entry.delete(), catch: ObjectModelError.refused(`delete of ${entry.nativePath}`) }), UxpHost.exists(entry.nativePath)).pipe(Effect.orDie),
        );
        yield* write(file);
        const image = yield* Effect.try({ try: () => new Uint8Array(fs.readFileSync(file.nativePath)), catch: ObjectModelError.refused(`read of ${file.nativePath}`) });
        const { width, height } = yield* Effect.try({ try: () => imageSize(image), catch: ObjectModelError.refused(`image size of ${file.nativePath}`) });
        return { image, width, height };
    }, Effect.scoped);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeGlobalRequire = Schema.decodeUnknownEffect(Schema.Struct({ require: HostObject.Callable }));
const decodeHostApplication = Schema.decodeUnknownEffect(Schema.Struct({ applicationPath: Schema.NonEmptyString }));
const uniqueName = Effect.zipWith(Clock.currentTimeNanos, Random.nextIntBetween(0, Number.MAX_SAFE_INTEGER), (at, salt) => `${at}-${salt}`);

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpHost };
