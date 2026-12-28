import { Buffer } from 'node:buffer';
import { Context, Effect, Layer, Option, PlatformError, Predicate, Schema, Struct } from 'effect';
import { Ffi } from '#/ffi';
import { Processes } from '#/processes';
import { sdk } from '#/sdk';

// --- [VALUES] --------------------------------------------------------------------------

const INFORMATION = { ...sdk.enumerations.SecCodeCopySigningInformation, ...Struct.pick(sdk.enumerations.SecCSFlags, ['kSecCSUseClassicalSignature', 'kSecCSUsePostQuantumSignature']) };

// --- [TYPES] ---------------------------------------------------------------------------

type Instance = typeof Processes.Instance.Type;

const SigningNumbers = Schema.Struct({
    kSecCodeInfoFlags: Schema.OptionFromOptionalKey(Schema.Int),
    kSecCodeInfoStatus: Schema.OptionFromOptionalKey(Schema.Int),
    kSecCodeInfoDigestAlgorithm: Schema.OptionFromOptionalKey(Schema.Int),
    kSecCodeInfoDigestAlgorithms: Schema.Int.pipe(Schema.Array, Schema.OptionFromOptionalKey),
});

class CodeSignature extends Context.Service<CodeSignature>()('@rasm/darwin/code-signature/CodeSignature', {
    make: Effect.gen(function* () {
        const [{ ffi, functions, symbols, adopt, createValue, readDictionary, checkMach, checkStatus }, processes] = yield* Effect.all([Ffi, Processes]);
        const { TASK_AUDIT_TOKEN, TASK_AUDIT_TOKEN_COUNT } = sdk.constants;
        const module: string = CodeSignature.key;
        const describe = Ffi.describeCall(module);
        const call = (method: string, syscall: { readonly name: string }, target: string | Instance) => describe(method, syscall, Predicate.isString(target) ? target : target.pid);
        const { mach_task_self_ } = symbols;
        const task = ffi.getUint32(mach_task_self_());
        const code = (target: string | Instance, method: string) =>
            Predicate.isString(target)
                ? Effect.gen(function* () {
                      const url = yield* Effect.fromOption(adopt(yield* Ffi.scopedStack, functions.CFURLCreateFromFileSystemRepresentation(null, Buffer.from(target), Buffer.byteLength(target), 0)), (): PlatformError.PlatformError =>
                          PlatformError.badArgument({ module, method, description: `path ${target} forms no file URL` }),
                      );
                      return yield* checkStatus(call(method, functions.SecStaticCodeCreateWithPath, target), ({ result }) => functions.SecStaticCodeCreateWithPath(url, 0, result));
                  })
                : Effect.gen(function* () {
                      const stack = yield* Ffi.scopedStack;
                      const name = new Uint32Array(1);
                      yield* checkMach(call(method, functions.task_name_for_pid, target), () => functions.task_name_for_pid(task, target.pid, name));
                      const port = stack.adopt(name[0] ?? 0, (right) => {
                          functions.mach_port_deallocate(task, right);
                      });
                      const token = new Uint32Array(TASK_AUDIT_TOKEN_COUNT);
                      const count = Uint32Array.of(TASK_AUDIT_TOKEN_COUNT);
                      const called = call(method, functions.task_info, target);
                      yield* checkMach(called, () => functions.task_info(port, TASK_AUDIT_TOKEN, token, count));
                      yield* count[0] === token.length ? Effect.void : Effect.fail(Ffi.invalidError(called, `wrote ${count[0]} of ${token.length} audit words`));
                      const attributes = yield* Effect.fromResult(createValue({ [sdk.strings.SecCodeCopyGuestWithAttributes.kSecGuestAttributeAudit]: new Uint8Array(token.buffer) }, stack));
                      return yield* checkStatus(call(method, functions.SecCodeCopyGuestWithAttributes, target), ({ result }) => functions.SecCodeCopyGuestWithAttributes(null, attributes, 0, result));
                  }).pipe(
                      Effect.exit,
                      Effect.tap(() => processes.verify(target)),
                      Effect.flatten,
                  );
        return {
            information: Effect.fnUntraced(function* <Target extends string | Instance>(target: Target, kinds: readonly (Target extends string ? Exclude<keyof typeof INFORMATION, 'kSecCSDynamicInformation'> : keyof typeof INFORMATION)[]) {
                const called = call('information', functions.SecCodeCopySigningInformation, target);
                const codeObject = yield* code(target, 'information');
                const information = yield* checkStatus(called, ({ result }) => functions.SecCodeCopySigningInformation(codeObject, Ffi.encodeFlags(INFORMATION, kinds), result)).pipe(Effect.flatMap((dictionary) => readDictionary(dictionary, sdk.strings.SecCodeCopySigningInformation, called)));
                const numbers = yield* decodeSigningNumbers(information).pipe(Effect.mapError((cause) => Ffi.invalidError(called, cause)));
                const algorithm = (value: number) => Ffi.decodeEnum(sdk.enumerations.SecCSDigestAlgorithm, value, called);
                return {
                    ...information,
                    ...numbers.kSecCodeInfoFlags.pipe(
                        Option.map((bits) => Ffi.decodeFlags(sdk.enumerations.SecCodeSignatureFlags, bits)),
                        Option.bindTo('kSecCodeInfoFlags'),
                        Option.getOrUndefined,
                    ),
                    ...numbers.kSecCodeInfoStatus.pipe(
                        Option.map((bits) => Ffi.decodeFlags(sdk.enumerations.kSecCodeInfoStatus, bits)),
                        Option.bindTo('kSecCodeInfoStatus'),
                        Option.getOrUndefined,
                    ),
                    ...(yield* numbers.kSecCodeInfoDigestAlgorithm.pipe(Option.map(algorithm), Effect.transposeOption, Effect.map(Option.bindTo('kSecCodeInfoDigestAlgorithm')), Effect.map(Option.getOrUndefined))),
                    ...(yield* numbers.kSecCodeInfoDigestAlgorithms.pipe(Option.map(Effect.forEach(algorithm)), Effect.transposeOption, Effect.map(Option.bindTo('kSecCodeInfoDigestAlgorithms')), Effect.map(Option.getOrUndefined))),
                };
            }, Effect.scoped),
            validate: Effect.fnUntraced(function* <Target extends string | Instance>(target: Target, checks: readonly (keyof typeof sdk.enumerations.SecCSFlags | (Target extends string ? keyof typeof sdk.enumerations.SecStaticCodeCheckValidity : never))[], requirement?: string) {
                const codeObject = yield* code(target, 'validate');
                const stack = yield* Ffi.scopedStack;
                const required = yield* Option.fromUndefinedOr(requirement).pipe(
                    Option.map((text) => Effect.fromResult(createValue(text, stack))),
                    Option.map(Effect.flatMap((parsed) => checkStatus(call('validate', functions.SecRequirementCreateWithStringAndErrors, target), ({ result, error }) => functions.SecRequirementCreateWithStringAndErrors(parsed, 0, error, result)))),
                    Effect.transposeOption,
                );
                const check = Predicate.isString(target) ? functions.SecStaticCodeCheckValidityWithErrors : functions.SecCodeCheckValidityWithErrors;
                yield* checkStatus(call('validate', check, target), ({ error }) =>
                    check(
                        codeObject,
                        Ffi.encodeFlags({ ...sdk.enumerations.SecCSFlags, ...sdk.enumerations.SecStaticCodeCheckValidity }, checks),
                        Option.getOrElse(required, () => 0n),
                        error,
                    ),
                );
            }, Effect.scoped),
        };
    }),
}) {
    static readonly layerNoDeps = Layer.effect(this, this.make);
    static readonly layer = this.layerNoDeps.pipe(Layer.provide([Processes.layer, Ffi.layer]));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSigningNumbers = Schema.decodeUnknownEffect(SigningNumbers);

// --- [EXPORTS] -------------------------------------------------------------------------

export { CodeSignature };
