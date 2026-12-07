# [FILES_ENCODING]

## [01]-[FILES_AND_FILTERS]

`FileSystem` and `Path` enter from platform layers, streaming file bytes directly into `effect/encoding` channels:

```ts
const records = (file: string) => Stream.unwrap(FileSystem.FileSystem.useSync((fs) => fs.stream(file))).pipe(Stream.pipeThroughChannel(Ndjson.decodeSchema(ItemRow)()));
```

`ItemRow` is the line record schema. File, glob, and filter primitives:
- `fs.stream(file, { offset, bytesToRead })` reads byte ranges; `Stream.run(bytes, fs.sink(file))` closes descriptors when streams finish
- `fs.readDirectoryEntries(dir)` yields names with entry types, where `readDirectory` yields names alone
- `fs.makeTempFileScoped({ suffix })` and `fs.makeTempDirectoryScoped()` remove paths when their scope closes
- `fs.watch(path, { recursive, onReady })` streams `Create`, `Update`, and `Remove` events, invoking `onReady` once buffering begins
- `path.resolveWithin(root, input)` returns `Option.none()` for paths escaping `root` or holding their own root without following symlinks
- `fs.glob(input, { root })` accepts `PathFilter.Input` (`!` or `PathFilter.restrict` excludes, `PathFilter.select(..., { dot: true })` adds dotfiles)
- `Glob.make(pattern, { dot })` compiles once for `Glob.match(glob, path)` without disk access; `Glob.escape(text)` escapes literal segments
- `PathFilter.make` and `select` evaluate `include`/`exclude` rules (`subtree`: `'barrier'`, `'inherit'`, `'self'`), joined via `concat`/`restrict`
- `IgnoreFile.gitignore(source, { scope })` parses `.gitignore` into a barrier `PathFilter`
- `IgnoreFile.dockerignore(source)` returns `Result<PathFilter, IgnoreFile.ParseError>` with BuildKit subtree inheritance semantics

## [02]-[ENCODING]

`effect/encoding` provides text formats, streaming records, binary schemas, and archives:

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

Streaming channels connect via `Stream.pipeThroughChannel` (`decodeSchema` over bytes, `decodeSchemaString` over text). Map CSV column headers to schema fields through `Schema.encodeKeys`:

```ts
const rows = (csv: string, headers: { readonly [K in keyof ItemRow]: string }) =>
    Stream.make(csv).pipe(Stream.pipeThroughChannel(Csv.decodeSchemaString(ItemRow.pipe(Schema.encodeKeys(headers)))({ headers: true, ignoreEmptyLines: true })), Stream.runCollect);
```

`ItemRow` is a `Schema.Class` row schema; empty cells for optional fields decode as missing keys:
- `Yaml.parse` parses single YAML 1.2 documents with YAML 1.1 merge keys (`<<`) and fails streams; `Yaml.parseAll` handles `---` streams
- `Toml.parse` normalizes minute-only TOML 1.1 times to `:00`; patch layout-preserving TOML/JSONC with `@decimalturn/toml-patch` or `jsonc-parser`
- `Xml.decode` and `decodeString` reject external entities and DTD expansion; `namespaces: 'strict'` populates `Namespaces`, `namespace`, `localName`
- `Xml.attribute(element, namespace, localName)` reads namespaced attributes; `Xml.resolveQName(element, value)` returns `Option<Xml.QName>`
- `Xml.toEvents(element)` converts an `Xml.Element` tree to events for `Xml.encodeString`
- `SchemaBinary.toCodec(S, { fingerprint })` derives deterministic binary codecs (`fingerprint: true` uses positional frames without evolution)
- `SchemaBinary` encoded buffers can alias shared backing memory; copy via `bytes.slice()` before retaining across calls
- `Schema.Uint8ArrayFromHex` and `Schema.Uint8ArrayFromBase64` decode byte fields embedded inside structs
- Default limits: `Csv` `maxRecordSize` 1 MiB, `Sse` `maxEventSize` 10 MiB, `JsonArray` and `Xml.elements` 16 MiB; bound `Ndjson` with `maxLineBytes`
- `Zip.fileStream(name, fs.stream(file), { mode })` through `Zip.encode()` streams archives (default mtime 1980-01-01, deflate; `Store` takes `size`)
- Validate archive paths from `Zip.decode()` and `Tar.decode()` through `path.resolveWithin(root, header.path)` before writing files

## [03]-[PROTOBUF]

`effect/protobuf` (`ProtobufDescriptor`, `ProtobufDescriptorProto`, `ProtobufMessage`, `ProtobufReader`, `ProtobufWriter`) decodes and encodes wire Protocol Buffers without code generation:
- `ProtobufDescriptor.make(fileDescriptorProtos)` resolves editions `proto2`, `proto3`, `2023`, `2024`, and `2026` (`getMessage`, `getEnum`)
- `ProtobufMessage.decode` and `encode` return `Result<..., ProtobufMessageError>` preserving field paths and `[ProtobufMessage.unknownFields]`
- `ProtobufReader` and `ProtobufWriter` provide low-level binary varint, length-delimited, and group frame codecs
