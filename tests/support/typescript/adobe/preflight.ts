import { cpus } from 'node:os';
import { arch, platform } from 'node:process';
import { layer } from '@effect/platform-node/NodeServices';
import type { Suite } from '@rasm/nx/benchmark/suite';
import { run } from '@rasm/process/child/run';
import { Cause, DateTime, Effect, Option, Schema } from 'effect';
import { AtelierSession } from '#/adobe/atelier-session';
import { SuiteRecorder } from '#/adobe/suite-recorder';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MODAL_PROBES: Record<Parameters<typeof AtelierSession.open>[0], string> = {
    photoshop: 'const ps = require("photoshop"); return { ok: Array.isArray(ps.app.documents), count: ps.app.documents.length };',
    indesign: 'const id = require("indesign"); return { ok: !id.app.modalState, count: id.app.documents.length };',
    illustrator: 'return { ok: app.documents.length >= 0, count: app.documents.length };',
    acrobat: 'return { ok: Array.isArray(app.activeDocs), count: app.activeDocs.length };',
};

// --- [MODELS] --------------------------------------------------------------------------

const ReadyProbe = Schema.Struct({ ok: Schema.Literal(true) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const readCommandLine = (command: readonly [string, ...string[]]) =>
    run(command).pipe(
        Effect.provide(layer),
        Effect.map(({ stdout }) => Option.liftPredicate(stdout.trim(), (text) => text.length > 0)),
        Effect.orElseSucceed(Option.none<string>),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const Preflight = {
    acquire: Effect.fn('Preflight.acquire')(function* (host: Parameters<typeof AtelierSession.open>[0]) {
        const session = yield* AtelierSession.open(host);
        const [listed, probe, cpuModel, commit, now] = yield* Effect.all([session.listApplication(), session.execute(MODAL_PROBES[host]), readCommandLine(['sysctl', '-n', 'machdep.cpu.brand_string']), readCommandLine(['git', 'rev-parse', '--short', 'HEAD']), DateTime.now]);
        const provenance: NonNullable<Suite['host']> = {
            platform,
            arch,
            ...Option.match(cpuModel, { onNone: () => ({}), onSome: (value) => ({ cpuModel: value }) }),
            cpuCores: cpus().length,
            ...Option.match(commit, { onNone: () => ({}), onSome: (value) => ({ commit: value }) }),
            capturedAt: DateTime.formatIso(now),
        };
        if (!Option.exists(probe, Schema.is(ReadyProbe))) {
            return yield* new Cause.IllegalArgumentError(`${host} host preflight failed: modal dialog active or host unresponsive`);
        }
        return {
            session,
            provenance,
            appName: listed.installation?.name ?? host,
            appVersion: listed.installation?.version ?? 'unknown',
            appBuild: listed.installation?.build ?? 'unknown',
            recorder: new SuiteRecorder(host, provenance),
        };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Preflight };
