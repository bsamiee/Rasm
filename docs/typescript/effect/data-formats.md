# [EFFECT_DATA_FORMATS]

Text, binary, archive, protobuf, and GraphQL codecs over `effect/encoding`, `effect/protobuf`, and `effect/graphql` 4.2.1.

## [01]-[ENCODING]

`effect/encoding` exports 17 modules replacing third-party parser, archive, and streaming libraries:

| [INDEX] | [MODULE]        | [ROLE]                                                                                                |
| :-----: | :-------------- | :---------------------------------------------------------------------------------------------------- |
|  [01]   | `Toml`          | TOML 1.1 parser and encoder (replaces `smol-toml`; normalizes minute-only times to `:00`)             |
|  [02]   | `Yaml`          | YAML 1.2 parser with YAML 1.1 merge keys (`<<`) and `Yaml.parseAll` streams (replaces `yaml` `parse`) |
|  [03]   | `Xml`           | XML parser and serializer (replaces `fast-xml-parser` and `fast-xml-builder`)                         |
|  [04]   | `Csv`           | RFC 4180 CSV parser and formatter (replaces `papaparse` and `csv-parse`/`csv-stringify`)              |
|  [05]   | `Ini`           | INI configuration parser and formatter (replaces `ini`)                                               |
|  [06]   | `Json5`         | JSON5 parser and encoder (replaces `json5`)                                                           |
|  [07]   | `Jsonc`         | JSON with comments and trailing commas parser (replaces `jsonc-parser` `parse`/`parseTree`)           |
|  [08]   | `JsonArray`     | Streaming JSON array element decoder                                                                  |
|  [09]   | `Ndjson`        | Newline-delimited JSON stream encoder and decoder                                                     |
|  [10]   | `Sse`           | Server-Sent Events parser and encoder (replaces `eventsource-parser`)                                 |
|  [11]   | `Zip`           | ZIP reader and writer for web and Workers (replaces `fflate`, `jszip`, `adm-zip`, `archiver`)         |
|  [12]   | `Tar`           | Streaming TAR reader and writer (replaces `tar` and `tar-stream`)                                     |
|  [13]   | `SchemaBinary`  | Deterministic binary codec derived directly from `Schema`                                             |
|  [14]   | `Base64`        | Standard Base64 string/byte encoding and decoding                                                     |
|  [15]   | `Base64Url`     | URL-safe Base64 encoding without padding                                                              |
|  [16]   | `Hex`           | Hexadecimal byte encoding and decoding                                                                |
|  [17]   | `EncodingError` | Shared tagged decode/encode error type returned across encoding modules                               |

Parser notes and workspace rules:
- `Yaml.parse` rejects multi-document streams; call `Yaml.parseAll(input)` for `---`-separated documents
- `jsonc-parser` and `@decimalturn/toml-patch` serve layout-preserving edits (`modify`, `applyEdits`), never plain parsing
- On Node 27 experimental workers, `node:zlib` handles ZIP when native compression is needed; use `Zip` on web and Workers

## [02]-[PROTOBUF]

`effect/protobuf` exports 5 modules for wire-level Protocol Buffers encoding, decoding, and descriptors:

| [INDEX] | [MODULE]                  | [ROLE]                                                                     |
| :-----: | :------------------------ | :------------------------------------------------------------------------- |
|  [01]   | `ProtobufMessage`         | Typed protobuf message schemas and wire codec derivation                   |
|  [02]   | `ProtobufReader`          | Low-level binary wire reader (varints, length-delimited fields, groups)    |
|  [03]   | `ProtobufWriter`          | Low-level binary wire writer producing compact `Uint8Array` frames         |
|  [04]   | `ProtobufDescriptor`      | Runtime descriptor lookup and reflection helpers                           |
|  [05]   | `ProtobufDescriptorProto` | Schema definitions for `google.protobuf.FileDescriptorSet` and descriptors |

## [03]-[GRAPHQL]

`effect/graphql` exports 7 modules for schema-typed GraphQL clients, paired with `@effect/graphql-generator@4.2.1`:

| [INDEX] | [MODULE]             | [ROLE]                                                                        |
| :-----: | :------------------- | :---------------------------------------------------------------------------- |
|  [01]   | `GraphQL`            | Operation definitions (`query`, `mutation`, `subscription`) over `Schema`     |
|  [02]   | `GraphQLGroup`       | Composes GraphQL operations with shared middleware and error unions           |
|  [03]   | `GraphQLResolver`    | Batches `GraphQLClient` calls via `RequestResolver` inside Effect layers      |
|  [04]   | `GraphQLMiddleware`  | Request-scoped auth, tracing, and context injection                           |
|  [05]   | `GraphQLProtocol`    | Client wire protocols (`layerHttp`, `layerWebSocket`) for queries and streams |
|  [06]   | `GraphQLClient`      | Typed GraphQL client executing operations over `HttpClient`                   |
|  [07]   | `GraphQLClientError` | Typed GraphQL transport, HTTP, and operation errors                           |

`@effect/graphql-generator@4.2.1` provides CLI binary `graphqlgen` to emit typed `effect/graphql` operations and `Schema` models from `.graphql` documents.
