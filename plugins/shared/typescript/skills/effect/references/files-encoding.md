# [FILES_ENCODING]

## [01]-[FILES_AND_FILTERS]

`FileSystem` streams bytes straight into an encoding channel:

```ts
import { FileSystem, Schema, Stream } from 'effect';
import { Ndjson } from 'effect/encoding';

const Row = Schema.Struct({ sku: Schema.NonEmptyString, quantity: Schema.Finite });

const rows = (file: string) =>
    Stream.unwrap(FileSystem.FileSystem.useSync((fs) => fs.stream(file))).pipe(Stream.pipeThroughChannel(Ndjson.decodeSchema(Row)()));
```

- `fs.stream(file, { offset, bytesToRead })` reads a byte range, and `Stream.run(bytes, fs.sink(file))` writes and closes the file
- `fs.readDirectoryEntries(dir)` pairs each name with its entry type
- `fs.makeTempFileScoped({ suffix })` and `fs.makeTempDirectoryScoped()` delete their path as the scope closes
- `fs.watch(path, { recursive, onReady })` streams `Create`, `Update`, and `Remove`, calling `onReady` once it buffers
- `path.resolveWithin(root, input)` returns `Option.none()` for input that leaves `root`, and reads no symlink
- `fs.glob(input, { root })` takes a `PathFilter.Input`, where `!` or `PathFilter.restrict` excludes and `{ dot: true }` adds dotfiles
- `Glob.make(pattern)` compiles once for `Glob.match(glob, path)` off the disk, `Glob.escape(text)` quoting a literal segment
- `PathFilter.select` rules set `subtree` to `'barrier'`, `'inherit'`, or `'self'`, and filters join by `concat` and `restrict`
- `IgnoreFile.gitignore(source, { scope })` parses `.gitignore`, and `IgnoreFile.dockerignore(source)` BuildKit rules into a `Result`

## [02]-[ENCODING]

Each format is a pure parser or a streaming channel:

| [INDEX] | [FORMAT]                | [DECODE]                                    | [ENCODE]                                 | [OUTCOME]          |
| :-----: | :---------------------- | :------------------------------------------ | :--------------------------------------- | :----------------- |
|  [01]   | Hex, Base64, Base64 URL | `Hex`, `Base64`, `Base64Url` `decode`       | `Hex`, `Base64`, `Base64Url` `encode`    | `Result`           |
|  [02]   | YAML                    | `Yaml.parse`, `Yaml.parseAll`               | `Yaml.stringify`, `Yaml.stringifyAll`    | `Result`           |
|  [03]   | TOML, JSONC, JSON5      | `Toml.parse`, `Jsonc.parse`, `Json5.parse`  | None (parse-only)                        | `Result`           |
|  [04]   | INI                     | `Ini.parse`                                 | None (parse-only)                        | Total record       |
|  [05]   | NDJSON, CSV, JSON array | `Ndjson`, `Csv`, `JsonArray` `decodeSchema` | `Ndjson`, `Csv` `encodeSchema`           | Record channel     |
|  [06]   | Server-sent events      | `Sse.decodeSchema`, `Sse.decodeDataSchema`  | `Sse.encode`, `Sse.encodeSchema`         | Event channel      |
|  [07]   | XML                     | `Xml.decode`, `decodeString`, `elements`    | `Xml.encode`, `encodeString`, `toEvents` | Event/tree channel |
|  [08]   | Tar, Zip                | `Tar.decode`, `Zip.decode`                  | `Tar.encode`, `Zip.encode`               | Entry channel      |
|  [09]   | Schema binary           | `SchemaBinary.toCodec(S)`, `parser`         | `SchemaBinary.toCodec(S)`                | `Schema.Codec`     |

`decodeSchema` channels take bytes and `decodeSchemaString` text, and `Schema.encodeKeys` maps fields to CSV headers:

```ts
import { Schema, Stream } from 'effect';
import { Csv } from 'effect/encoding';

const Line = Schema.Struct({ sku: Schema.NonEmptyString, quantity: Schema.FiniteFromString }).pipe(
    Schema.encodeKeys({ sku: 'Item', quantity: 'Qty' }),
);

const lines = (csv: Stream.Stream<string>) =>
    csv.pipe(Stream.pipeThroughChannel(Csv.decodeSchemaString(Line)({ headers: true, ignoreEmptyLines: true })));
```

- Empty CSV cells of optional fields decode as missing keys
- `Yaml.parse` reads one YAML 1.2 document with merge keys (`<<`), and `Yaml.parseAll` a `---` stream
- TOML and JSONC edits that keep layout use `@decimalturn/toml-patch` and `jsonc-parser`, as their modules here parse alone
- `Xml.decode` refuses external entities and DTD expansion, and `namespaces: 'strict'` resolves prefixes
- `Xml.attribute(element, namespace, localName)` and `Xml.resolveQName(element, value)` read by namespace
- `SchemaBinary.toCodec(S, { fingerprint: true })` drops field names for a smaller frame that another schema version cannot read
- `SchemaBinary` bytes can share a buffer, so `bytes.slice()` copies them before they outlive the call
- `Schema.Uint8ArrayFromHex` and `Schema.Uint8ArrayFromBase64` decode bytes inside a struct
- `Csv` caps a record at 1 MiB (`maxRecordSize`), `Sse` an event at 10 (`maxEventSize`), and `Ndjson` reads lines of any length until `maxLineBytes`
- `Sse` decoders fail with `Sse.Retry` at a `retry:` line, its `duration` and `lastEventId` being what a reconnect takes
- `Zip.fileStream(name, fs.stream(file), { mode })` adds an entry to `Zip.encode()` without buffering it
- Entries of `Zip.decode()` and `Tar.decode()` pass `path.resolveWithin(root, header.path)` before a write

## [03]-[PROTOBUF]

Protocol Buffers decode from descriptors at run time, with no generated code:
- `ProtobufDescriptor.make(fileDescriptorProtos)` resolves `proto2`, `proto3`, and editions, read by `getMessage` and `getEnum`
- `ProtobufMessage.decode` and `encode` return a `Result` with the failing field's path, and keep fields under `[ProtobufMessage.unknownFields]`
- `ProtobufReader` and `ProtobufWriter` read and write varints, length-delimited fields, and groups
