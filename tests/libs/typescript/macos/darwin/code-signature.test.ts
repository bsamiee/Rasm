import process from 'node:process';
import { layer as nodeServices } from '@effect/platform-node/NodeServices';
import { assert, layer, vi } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { CodeSignature } from '@rasm/darwin/code-signature';
import { Ffi } from '@rasm/darwin/ffi';
import { Processes } from '@rasm/darwin/processes';
import { Effect, FileSystem, Layer, PlatformError, Stream } from 'effect';
import { ChildProcess } from 'effect/process';

// --- [FIXTURES] ------------------------------------------------------------------------

const exited = PlatformError.systemError({ _tag: 'NotFound', module: 'Processes', method: 'verify', pathOrDescriptor: 700 });

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.mergeAll(CodeSignature.layer, Processes.layer, nodeServices), { excludeTestServices: true })('CodeSignature of files and processes', (suite) => {
    suite.effect(
        'reads what `codesign` wrote and refuses the file once a byte of it changed',
        Effect.fnUntraced(function* () {
            const [signature, fs] = yield* Effect.all([CodeSignature, FileSystem.FileSystem]);
            const path = `${yield* fs.makeTempDirectoryScoped()}/signed`;
            yield* fs.writeFileString(path, 'first');
            assert.strictEqual((yield* Effect.flip(signature.validate(path, []))).reason._tag, 'InvalidData');
            const { exitCode } = yield* ChildProcess.make('codesign', ['--sign', '-', '--identifier', 'org.example.demo', path], { stderr: 'inherit' });
            assert.strictEqual(yield* exitCode, 0);
            const information = yield* signature.information(path, ['kSecCSSigningInformation']);
            assert.deepInclude<unknown>(information, { kSecCodeInfoIdentifier: 'org.example.demo', kSecCodeInfoFlags: ['kSecCodeSignatureAdhoc'], kSecCodeInfoDigestAlgorithm: 'kSecCodeSignatureHashSHA256' });
            yield* signature.validate(path, [], 'identifier "org.example.demo"');
            assert.strictEqual((yield* Effect.flip(signature.validate(path, [], 'identifier "org.example.other"'))).reason._tag, 'InvalidData');
            yield* fs.writeFileString(path, 'forst');
            assert.strictEqual((yield* Effect.flip(signature.validate(path, []))).reason._tag, 'InvalidData');
        }),
    );

    suite.effect(
        'finds a running process signed like the program it runs',
        Effect.fnUntraced(function* () {
            const [signature, processes] = yield* Effect.all([CodeSignature, Processes]);
            const child = yield* ChildProcess.make(process.execPath, ['-e', 'console.log(); process.stdin.resume()'], { stdin: 'pipe', stderr: 'inherit' });
            yield* child.stdout.pipe(Stream.take(1), Stream.runDrain);
            const running = yield* processes.instance(child.pid);
            yield* signature.validate(running, []);
            assert.deepStrictEqual(yield* signature.information(running, ['kSecCSSigningInformation']), yield* signature.information(process.execPath, ['kSecCSSigningInformation']));
        }),
    );
});

layer(Layer.mergeAll(CodeSignature.layerNoDeps.pipe(Layer.provide([Layer.mock(Processes, { verify: () => Effect.fail(exited) }), Ffi.layer])), Ffi.layer))('CodeSignature of a scripted Security framework', (suite) => {
    suite.effect(
        'names every known bit and value of signing information and keeps the unknown bits',
        Effect.fnUntraced(function* () {
            const [{ functions, createValue }, stack, signature] = yield* Effect.all([Ffi, Ffi.scopedStack, CodeSignature]);
            const code = yield* Effect.fromResult(createValue('static code', stack));
            const information = yield* Effect.fromResult(createValue({ identifier: 'org.example.demo', flags: 6, status: 3, 'digest-algorithm': 2, 'digest-algorithms': [1, 4] }, stack));
            vi.spyOn(functions, 'SecStaticCodeCreateWithPath').mockImplementation((_url, _flags, result) => {
                assertInstanceOf(result, BigUint64Array);
                result.set([functions.CFRetain(code)]);
                return 0;
            });
            const copied = vi.spyOn(functions, 'SecCodeCopySigningInformation').mockImplementation((_code, _flags, result) => {
                assertInstanceOf(result, BigUint64Array);
                result.set([functions.CFRetain(information)]);
                return 0;
            });
            assert.deepStrictEqual<unknown>(yield* signature.information('/usr/local/bin/demo', ['kSecCSSigningInformation', 'kSecCSRequirementInformation']), {
                kSecCodeInfoIdentifier: 'org.example.demo',
                kSecCodeInfoFlags: ['kSecCodeSignatureAdhoc', 4],
                kSecCodeInfoStatus: ['CS_VALID', 'CS_ADHOC'],
                kSecCodeInfoDigestAlgorithm: 'kSecCodeSignatureHashSHA256',
                kSecCodeInfoDigestAlgorithms: ['kSecCodeSignatureHashSHA1', 'kSecCodeSignatureHashSHA384'],
            });
            assert.deepStrictEqual(
                copied.mock.calls.map(([codeObject, flags]) => [codeObject, flags]),
                [[code, 6]],
            );
        }),
    );

    suite.effect(
        'refuses the code of a process that exited while its token was read',
        Effect.fnUntraced(function* () {
            const [{ functions, createValue }, stack, signature] = yield* Effect.all([Ffi, Ffi.scopedStack, CodeSignature]);
            const code = yield* Effect.fromResult(createValue('guest code', stack));
            vi.spyOn(functions, 'task_name_for_pid').mockReturnValue(0);
            vi.spyOn(functions, 'task_info').mockReturnValue(0);
            vi.spyOn(functions, 'SecCodeCopyGuestWithAttributes').mockImplementation((_host, _attributes, _flags, result) => {
                assertInstanceOf(result, BigUint64Array);
                result.set([functions.CFRetain(code)]);
                return 0;
            });
            const checked = vi.spyOn(functions, 'SecCodeCheckValidityWithErrors').mockReturnValue(0);
            assert.strictEqual(yield* Effect.flip(signature.validate({ pid: 700, instance: '0' }, [])), exited);
            assert.strictEqual(checked.mock.calls.length, 0);
        }),
    );
});
