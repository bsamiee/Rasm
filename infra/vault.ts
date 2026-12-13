import { getItem, getVault, Item, type ItemArgs, Provider } from '@pulumi/onepassword';
import { secret } from '@pulumi/pulumi';
import { Effect, Option, Record } from 'effect';
import { InfraError } from '#/errors';
import type { Fleet } from '#/fleet';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Vault = Effect.fnUntraced(function* ({ tokenVault, secrets }: Pick<Fleet, 'tokenVault' | 'secrets'>, serviceAccountToken: string) {
    const provider = new Provider('tokens', { serviceAccountToken: secret(serviceAccountToken) });
    const { uuid: vault } = yield* Effect.tryPromise({ try: () => getVault({ name: tokenVault }, { provider }), catch: InfraError.from({ _tag: 'Missing' }, tokenVault) });
    const held = yield* Effect.all(
        Record.map(secrets, ({ item }) => Effect.option(Effect.tryPromise(() => getItem({ vault, title: item }, { provider })))),
        { concurrency: 'unbounded' },
    );
    return (row: keyof Fleet['secrets'], args: Omit<ItemArgs, 'vault' | 'title'>) => {
        const title = secrets[row].item;
        return new Item(title, { vault, title, ...args }, { provider, ...Option.match(held[row], { onNone: () => ({}), onSome: ({ id }) => ({ import: id }) }) }).title;
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Vault };
