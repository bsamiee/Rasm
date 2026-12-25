import { layer as nodeServices } from '@effect/platform-node/NodeServices';
import { expect, layer } from '@effect/vitest';
import { serveModel } from '@rasm/testing-claude-mods/serve-model';
import { Context, Deferred, Effect, FileSystem, Layer, Path, Schema } from 'effect';
import { PluginSession } from '#/plugin-session';

// --- [FIXTURES] ------------------------------------------------------------------------

class Desk extends Context.Service<Desk>()('@rasm/test-claude-mods/session/engine.test/Desk', {
    make: Effect.gen(function* () {
        const [fs, path, isSecondDone] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Deferred.make<void>()]);
        const home = yield* fs.makeTempDirectoryScoped();
        const file = path.join(home, 'color');
        yield* fs.writeFileString(file, 'cobalt');
        const answers = { 'name red': Deferred.await(isSecondDone).pipe(Effect.as({ text: ['red'] })), 'name blue': Deferred.succeed(isSecondDone, undefined).pipe(Effect.as({ text: ['blue'] })), 'Choose a color.': Effect.succeed({ text: ['blue ', 'and ', 'green'] }) };
        const { url } = yield* serveModel(({ unanswered }) => Object.entries(answers).find(([request]) => unanswered.includes(request))?.[1] ?? Effect.succeed({ text: ['noted'] }));
        return { file, session: yield* PluginSession.make({ plugin: 'sample-plugin', home, env: { ANTHROPIC_BASE_URL: url } }) };
    }),
}) {}

const decodeParts = Schema.decodeUnknownEffect(Schema.Struct({ value: Schema.Array(Schema.String) }));

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.effect(Desk, Desk.make).pipe(Layer.provideMerge(nodeServices)), { excludeTestServices: true })('a running session', (it) => {
    it.effect(
        'keeps the calls a mod makes itself out of its record',
        Effect.fnUntraced(function* () {
            const { file, session } = yield* Desk;

            expect(yield* session.evaluate('Engine.agent.call', { tool: 'Read', input: { file_path: file } })).toMatchObject({ value: { result: { file: { content: 'cobalt' } } } });
            expect(yield* session.evaluate('ToolCalls.read')).toStrictEqual({ value: [] });
        }),
    );

    it.effect(
        'streams the text of a model in order between its start and its end',
        Effect.fnUntraced(function* () {
            const { session } = yield* Desk;
            const { value } = yield* Effect.flatMap(session.evaluate('LanguageModel.stream', { model: 'haiku' }), decodeParts);

            expect([value[0], value.slice(1, -3).join(''), ...value.slice(-3)]).toStrictEqual(['text-start', 'blue and green', 'text-end', 'response-metadata', 'finish']);
        }),
    );

    it.effect(
        'answers a command by its name and its alias, and says why where it fails',
        Effect.fnUntraced(function* () {
            const { session } = yield* Desk;
            const call = '{"operation":"Label.read","args":[]}';

            expect(yield* Effect.forEach([`/evaluate ${call}`, `/compute ${call}`, '/evaluate {"operation":1}', '/evaluate {"operation":"Label.erase","args":[]}'], session.prompt)).toStrictEqual([
                expect.stringContaining('"blank"'),
                expect.stringContaining('"blank"'),
                expect.stringMatching(/\/evaluate failed: [\s\S]*operation/v),
                expect.stringContaining('/evaluate failed: no operation Label.erase'),
            ]);
        }),
    );

    it.effect(
        'tells a mod that nobody could be asked, where no person sits at the session',
        Effect.fnUntraced(function* () {
            const { session } = yield* Desk;

            expect(yield* session.evaluate('Ui.ask', { question: 'Palette?', header: 'Palette', options: [{ label: 'Blue' }, { label: 'Red' }] })).toMatchObject({ failure: { _tag: 'Denied', event: 'agent.call' } });
        }),
    );

    it.effect(
        'answers each agent run at once with the completion of its own, whichever ends first, and starts one a mod keeps from the model',
        Effect.fnUntraced(function* () {
            const { session } = yield* Desk;
            const id: unknown = expect.stringMatching(/^\w+$/v);

            expect(yield* session.evaluate('Agents.runAll', 'name red', 'name blue')).toMatchObject({
                value: [
                    { answer: 'red', reason: 'answer' },
                    { answer: 'blue', reason: 'answer' },
                ],
            });
            expect(yield* session.evaluate('Engine.agent.launch', { subagent_type: 'colors', description: 'name green', prompt: 'name green' })).toStrictEqual({ value: id });
        }),
    );

    it.effect(
        'stays open until the work it detached ends',
        Effect.fnUntraced(function* () {
            const [fs, path, session] = yield* Effect.all([FileSystem.FileSystem, Path.Path, PluginSession.make({ plugin: 'sample-plugin' })]);
            const note = path.join(session.folder, 'note');
            yield* session.evaluate('Processes.later', note);
            yield* session.end;
            yield* session.exitStatus;

            expect(yield* fs.readFileString(note)).toBe('done');
        }),
    );
});
