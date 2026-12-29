import { Effect } from 'effect';
import { Host } from 'effect/net';
import { type GenericContainer, Wait } from 'testcontainers';

// --- [OPERATIONS] ----------------------------------------------------------------------

const start = <A extends AsyncDisposable>(make: () => { start(): Promise<A> }) => Effect.acquireDisposable(Effect.promise(() => make().start()));

const Container = {
    start,
    http: (port: number, path: string, make: () => GenericContainer) =>
        start(() => make().withExposedPorts(port).withWaitStrategy(Wait.forHttp(path, port))).pipe(Effect.map((container) => new URL(`http://${Host.formatHostPort(Host.hostPortFromInputUnsafe({ host: container.getHost(), port: container.getMappedPort(port) }))}`))),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Container };
