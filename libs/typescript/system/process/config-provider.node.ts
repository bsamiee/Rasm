import { homedir } from 'node:os';
import { Array, ConfigProvider, Struct } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const nodeConfigProvider = ({ name, providers = [], ...options }: Parameters<typeof ConfigProvider.fromEnv>[0] & { readonly name?: string | undefined; readonly providers?: readonly ConfigProvider.ConfigProvider[] | undefined } = {}) => {
    const environment = ConfigProvider.fromEnv(options);
    return [...Array.fromNullishOr(name).map((prefix) => ConfigProvider.constantCase(ConfigProvider.nested(environment, prefix))), ...providers, ConfigProvider.constantCase(environment), environment, ConfigProvider.fromUnknown(Struct.Record(['HOME', 'USERPROFILE'], homedir()))].reduce(ConfigProvider.orElse);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { nodeConfigProvider };
