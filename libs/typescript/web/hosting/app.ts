import { Array, type ByteSize, Data, type Duration, flow, type Record, type Schema, String } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Binding = Data.TaggedEnum<{
    sqlite: object;
    postgres: object;
    bucket: {
        readonly abort: Duration.Duration;
        readonly expire: Record.ReadonlyRecord<keyof typeof WebApp.modes, Record.ReadonlyRecord<string, Duration.Duration>>;
        readonly infrequentAccess: Record.ReadonlyRecord<string, Duration.Duration>;
        readonly cors: readonly { readonly origins: readonly string[]; readonly methods: readonly ('GET' | 'PUT' | 'POST' | 'DELETE' | 'HEAD')[]; readonly headers: readonly string[]; readonly exposed: readonly string[]; readonly age: Duration.Duration }[];
    };
    secret: object;
    text: { readonly value: string };
    json: { readonly value: Schema.MutableJson };
}>;
type Target = Data.TaggedEnum<{ Cloudflare: object; Machine: { readonly host: string } }>;

// --- [MODELS] --------------------------------------------------------------------------

class WebApp<const E extends Record.ReadonlyRecord<string, Binding> = Record.ReadonlyRecord<string, Binding>> extends Data.Class<{
    readonly name: string;
    readonly env: E;
    readonly allowed: readonly string[];
    readonly targets: readonly Target[];
    readonly limits: { readonly cpus: number; readonly memory: ByteSize.ByteSize };
}> {
    static readonly Binding = Data.taggedEnum<Binding>();
    static readonly Target = Data.taggedEnum<Target>();
    static readonly modes = { production: { suffix: '', kept: true }, disposable: { suffix: '-disposable', kept: false } } as const;
    static readonly bundle = { environment: 'node', entry: 'index', readiness: '/readyz', mode: 'MODE' } as const;

    resource(mode: keyof typeof WebApp.modes, ...variables: readonly string[]) {
        return `${Array.filter([this.name, ...variables], String.isNonEmpty)
            .map(flow(String.toLowerCase, String.snakeToKebab))
            .join('-')}${WebApp.modes[mode].suffix}`;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebApp };
