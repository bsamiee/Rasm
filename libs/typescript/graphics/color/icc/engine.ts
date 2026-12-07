import { Function, Option, Predicate, Result } from 'effect';
import jsColorEngine from 'jscolorengine';
import { ColorError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type DecodeFileFn = (this: jsColorEngine.Profile, binary: Uint8Array) => boolean;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isLoaded = (profile: jsColorEngine.Profile): boolean => profile.loaded && !profile.loadError && profile.lastError.err === 0;
const isDecodeFile = (value: unknown): value is DecodeFileFn => Predicate.isFunction(value);

const validateProfile = (raw: jsColorEngine.Profile, subject: string): Result.Result<jsColorEngine.Profile, ColorError> => Result.liftPredicate(raw, isLoaded, (profile) => ColorError.of({ _tag: 'Profile', detail: profile.lastError.text.trim() || 'failed to load ICC profile' }, subject)());

const runLoad = (setup: (raw: jsColorEngine.Profile) => void, detail: string, subject: string): Result.Result<jsColorEngine.Profile, ColorError> =>
    Result.try({
        try: () => {
            const raw = new jsColorEngine.Profile();
            setup(raw);
            return raw;
        },
        catch: ColorError.of({ _tag: 'Profile', detail }, subject),
    }).pipe(Result.flatMap((raw) => validateProfile(raw, subject)));

const loadBinary = (bytes: Uint8Array, subject: string): Result.Result<jsColorEngine.Profile, ColorError> => runLoad((raw) => raw.loadBinary(bytes, null, false), 'ICC binary decode threw', subject);
const loadVirtual = (virtualName: string, subject: string): Result.Result<jsColorEngine.Profile, ColorError> => runLoad((raw) => raw.loadVirtualProfile(virtualName), 'failed to load builtin profile', subject);

const loadEmbedded = (containerBytes: Uint8Array, subject: string): Result.Result<{ readonly profile: jsColorEngine.Profile; readonly bytes: Uint8Array }, ColorError> => {
    const captured: Uint8Array[] = [];
    return runLoad(
        (raw) => {
            Option.liftPredicate(Reflect.get(jsColorEngine.Profile.prototype, 'decodeFile'), isDecodeFile).pipe(
                Option.match({
                    onNone: Function.constVoid,
                    onSome: (decodeFile) => {
                        Reflect.set(raw, 'decodeFile', (binary: Uint8Array) => {
                            captured.push(binary);
                            return decodeFile.call(raw, binary);
                        });
                    },
                }),
            );
            raw.loadBinary(containerBytes, null, true);
        },
        'embedded ICC extraction threw',
        subject,
    ).pipe(
        Result.flatMap((profile) =>
            Result.liftPredicate(captured.at(-1), (bytes): bytes is Uint8Array => bytes !== undefined && bytes.byteLength >= profile.sizeBytes && profile.sizeBytes > 0, ColorError.of({ _tag: 'Profile', detail: 'no embedded ICC profile bytes captured' }, subject)).pipe(
                Result.map((bytes) => ({ profile, bytes: new Uint8Array(bytes.subarray(0, profile.sizeBytes)) })),
            ),
        ),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const IccEngine = { loadBinary, loadVirtual, loadEmbedded } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { IccEngine };
