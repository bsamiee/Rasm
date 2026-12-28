# [BOUNDARIES]

## [01]-[DECODE]

Untrusted input becomes domain values once, and each refusal names its field's path:

```rust
#[derive(Debug)]
pub struct Object<T>(PhantomData<T>);

impl<'de, T> Visitor<'de> for Object<T>
where T: Deserialize<'de>
{
    type Value = T;

    fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result { formatter.write_str("an object of named fields") }

    fn visit_map<A>(self, map: A) -> Result<T, A::Error>
    where A: MapAccess<'de> {
        T::deserialize(MapAccessDeserializer::new(map))
    }
}

impl<'de, T> DeserializeAs<'de, T> for Object<T>
where T: Deserialize<'de>
{
    fn deserialize_as<D>(deserializer: D) -> Result<T, D::Error>
    where D: Deserializer<'de> {
        deserializer.deserialize_map(Self(PhantomData))
    }
}

pub fn decoded<'de, T>(text: &'de [u8]) -> Result<T, Error<serde_json::Error>>
where T: Deserialize<'de> {
    let json = &mut serde_json::Deserializer::from_slice(text);
    let mut track = Track::new();
    Object::<T>::deserialize_as(serde_path_to_error::Deserializer::new(&mut *json, &mut track)).and_then(|value| json.end().map(|()| value)).map_err(|source| Error::new(track.path(), source))
}
```

Derived `Deserialize` accepts a record as a JSON list of its fields in order, and `Object` reads a map alone (`["a", []]` is refused):
- Fields holding a record take `#[serde_as(as = "Object<Line>")]`, a list of records `Vec<Object<Line>>`
- `Deserializer::end` refuses text after the document, which `serde_path_to_error::deserialize` accepts as it never calls `end`
- Keys a program reads are record fields, as a read from `serde_json::Value` (`pointer`, indexing) skips every type and path check

Forms serde reads in one pass keep the path, and forms it buffers report an enclosing position:

| [INDEX] | [FORM]                                                  | [REFUSAL_PATH]                                                  |
| :-----: | :------------------------------------------------------ | :-------------------------------------------------------------- |
|  [01]   | Record field, list index, map key of text or number     | Whole path (`lines[0].sku`)                                     |
|  [02]   | Map key decoded through `FromStr`                       | Whole path                                                      |
|  [03]   | Map key of an enum type                                 | `?` in place of key                                             |
|  [04]   | Externally tagged enum, serde's default                 | Whole path through variant (`change.renamed.name`)              |
|  [05]   | Adjacently tagged enum, tag key ahead of content        | Whole path through content key                                  |
|  [06]   | Adjacently tagged enum, content key first               | Enum's field                                                    |
|  [07]   | Internally tagged enum (`tag = "type"`)                 | Enum's field                                                    |
|  [08]   | `untagged` enum, or an enum with one `untagged` variant | Enum's field, each variant's refusal lost                       |
|  [09]   | Field of a `flatten` member                             | Record holding member                                           |
|  [10]   | `#[serde(try_from = "Raw")]`                            | Whole path inside `Raw`, conversion refusal at field holding it |

`nutype`'s derived `Deserialize` appends `Expected valid <Name>` to a refusal, and a text type keeping its own error decodes through `FromStr`:

```rust
#[nutype(validate(with = labelled, error = LabelError), derive(Debug, Clone, PartialEq, Eq, FromStr), derive_unchecked(DeserializeFromStr))]
pub struct Label(String);
```

`labelled` returns `Result<(), LabelError>`, and a refused label decodes to `LabelError`'s message alone at its field's path:
- `derive_unchecked` takes nutype's `derive_unchecked` feature, and `DeserializeFromStr` comes from `serde_with`
- `DeserializeFromStr` reads a JSON string alone, and a numeric newtype keeps nutype's `Deserialize`

Records ruled across fields decode through their own derive under `remote = "Self"`, and their `Deserialize` returns the constructor's outcome:

```rust
#[derive(Debug, Deserialize)]
#[serde(remote = "Self")]
pub struct Band {
    low: u16,
    high: u16,
}

impl Band {
    pub fn new(low: u16, high: u16) -> Result<Self, Failure> { (low < high).ok_or(Failure::Inverted { low, high }).map(|()| Self { low, high }) }
}

impl<'de> Deserialize<'de> for Band {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where D: Deserializer<'de> {
        let Self { low, high } = Self::deserialize(deserializer)?;
        Self::new(low, high).map_err(de::Error::custom)
    }
}
```

`remote = "Self"` derives an inherent `deserialize` that `Self::deserialize` calls ahead of the trait's, and `Failure` is the crate error, its `Inverted` variant naming both fields:
- Refused members keep their whole path (`band.low`), and an inverted pair reports the field holding the band
- Types decoding from another shape take `#[serde(try_from = "<Wire>")]` over a type of that shape (`[u16; 2]`)

Records borrow text from a buffer that outlives them:
- `&'a str` refuses a JSON string holding an escape (`\n`, `\"`), and `#[serde(borrow)] Cow<'a, str>` borrows unescaped text and owns the rest
- `#[serde(borrow)]` marks a `Cow` field and a field of a record holding a lifetime, a `Cow` without it owning every value

## [02]-[TAGGED_UNIONS]

Enums crossing a boundary keep serde's external tag, the one tag form keeping every path whatever the key order, and shared fields go in a record holding the enum:

```rust
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Event {
    pub item: Label,
    pub at: Timestamp,
    pub change: Change,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
pub enum Change {
    Created,
    Renamed {
        name: Label,
    },
    Removed,
    #[serde(other)]
    Unknown,
}
```

`{"item": "a", "at": "<time>", "change": {"renamed": {"name": "b"}}}` decodes into one `Event`, and a refused name reports `change.renamed.name`:
- Unit variants are a string (`"change": "created"`), and a variant with fields is one key holding them
- `#[serde(other)]` on a unit variant takes a string no variant names, and an unknown key holding fields stays refused
- Closed protocols omit `#[serde(other)]`, refusing an unknown string at decode
- Tag forms another party fixes take serde's matching attribute
- Untagged lines of mixed kinds decode once into an `untagged` enum of the kinds, as a decode per kind drops a path error per miss
- Types a program encodes and never decodes take the tag form their consumer reads, path loss being a cost of decode alone
- Encoded outcomes are an enum of their cases in place of `Result`, which encodes as `{"Ok": ..}`

Foreign enums whose wire text follows a case rule take a private mirror under `remote`, and the field reads it through `with`:

```rust
#[derive(Serialize, Deserialize)]
#[serde(remote = "Level", rename_all = "lowercase")]
enum LevelText {
    Error,
    Warn,
    Info,
    Debug,
    Trace,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct Filter {
    #[serde(with = "LevelText")]
    pub level: Level,
}
```

Derives check the mirror against `log::Level` variant by variant, and a variant the foreign enum adds fails to compile until the mirror names it.

## [03]-[FIELD_CONVERSIONS]

Fields hold their domain type (`Timestamp`, `[u8; 1]`, `Uuid`) and name its encoding in `#[serde_as(as = "<adapter>")]` under one `#[serde_as]` on the type, as text a field holds before encode (`format!`, `to_string`, a `FormatTime` writer) drops the type for every reader:

| [INDEX] | [WIRE]                             | [DECLARATION]                                     |
| :-----: | :--------------------------------- | :------------------------------------------------ |
|  [01]   | Text a type parses and renders     | `DisplayFromStr`                                  |
|  [02]   | Number or its text, number written | `PickFirst<(_, DisplayFromStr)>`                  |
|  [03]   | Bytes as base64 or hex text        | `Base64`, `Hex`                                   |
|  [04]   | Instant or duration in seconds     | `TimestampSeconds<i64>`, `DurationSeconds<i64>`   |
|  [05]   | One value or a list                | `OneOrMany<_>`                                    |
|  [06]   | Map refusing a repeated key        | `MapPreventDuplicates<_, _>`                      |
|  [07]   | Absent key for each `None`         | `#[skip_serializing_none]` on the type            |
|  [08]   | JSON forwarded unread              | `#[serde(borrow)] &'a RawValue`, `Box<RawValue>`  |
|  [09]   | Undeclared keys kept               | `#[serde(flatten)] rest: BTreeMap<String, Value>` |
|  [10]   | Undeclared keys refused            | `#[serde(deny_unknown_fields)]`                   |

`#[serde_as]` and `#[skip_serializing_none]` precede the derive, and adapters nest inside containers (`Vec<DisplayFromStr>`, `Option<Base64>`):
- `Option` fields decode an absent key as `None`, adapted ones included
- Attributes repeated across fields are one `#[serde_with::apply(<type> => #[serde(..)])]`, and a case rule for variant fields one `rename_all_fields`
- Plain maps keep the last of equal keys, and `MapPreventDuplicates` refuses a second at the map's path
- `deny_unknown_fields` beside `flatten` refuses a key no member reads at its record's path, the key named in the message alone
- `Base64` and `Hex` take serde_with's `base64` and `hex` features, jiff types its `jiff_1` feature, and `RawValue` serde_json's `raw_value` feature
- Foreign types no adapter covers take one marker implementing `SerializeAs` and `DeserializeAs` in place of a `with` function per field
- Hand-written `Serialize` writes composed text through `serializer.collect_str(&format_args!(..))`, with no `String` built first

## [04]-[BINARY]

One `binrw` declaration decodes and encodes a binary format, with byte order and magic on the type and each domain field built by its constructor:

```rust
#[binrw]
#[brw(little, magic = b"ITEM")]
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Frame {
    #[br(try_map = Quantity::try_new)]
    #[bw(map = |quantity| quantity.into_inner())]
    pub quantity: Quantity,
    #[br(temp)]
    #[bw(try_calc = u32::try_from(readings.len()))]
    count: u32,
    #[br(count = count)]
    pub readings: Vec<i16>,
}
```

`Quantity` is a `Copy` `nutype` over `u32`, as `bw` maps receive a reference, and `Frame::read(&mut Cursor::new(bytes))` names the stream position of a bad magic or a refused quantity:
- Length prefixes are `temp` on read and computed from the collection on write, `#[binrw]` preceding the derives to remove each `temp` field
- Peer counts of a `Vec<u8>` take `#[br(assert(count <= <limit>))]`, as `count` reserves every byte at once and grows wider items as they arrive
- Hand-written readers read a peer's length through `reader.take(length)` with nothing allocated ahead, refusing a short read as a truncation

## [05]-[CONFIGURATION]

Each setting has one source: arguments and environment variables decode through one `clap` `Parser` into the type each consumer reads, and settings files hold the rest:

```rust
#[derive(Debug, Parser)]
#[command(version, about)]
pub struct Args {
    #[arg(long)]
    pub settings: Vec<PathBuf>,
    #[arg(long, env, hide_env_values = true)]
    pub token: SecretString,
    #[arg(long, value_enum, default_value_t)]
    pub retention: Retention,
    #[arg(required = true, num_args = 1.., trailing_var_arg = true, allow_hyphen_values = true)]
    pub command: Vec<OsString>,
}
```

`Retention` derives `ValueEnum` and `Default`, and `TOKEN=<token> <program> --settings a.toml run -x` decodes every field:
- Variables the program reads under a dependency's name take its constant (`env = EnvFilter::DEFAULT_ENV`)
- Variables a dependency reads itself (`OTEL_EXPORTER_OTLP_ENDPOINT`) stay out of `Args` and reach it untouched
- Help states a field's purpose alone, as clap prints each default from `default_value_t`
- `hide_env_values` keeps a secret out of `--help`, `SecretString` redacts `Debug`, and `expose_secret` reads it at the call sending it
- Fields take the type their consumer reads (`SocketAddr`), and one whose `FromStr` passes a value the consumer refuses takes a `value_parser`
- Repeatable paths omit `value_delimiter`, a comma staying part of a path
- Child command lines are one trailing `Vec<OsString>`, and every word after the first positional reaches the child, flags included
- Flags selecting a fixed value are that value's `Option` (`#[arg(long, num_args = 0..=1, default_missing_value = "6")] level: Option<u8>`)

Decode an ordinary TOML file directly into the type its consumer needs. Serde owns field defaults, names and unknown fields.

```rust
#[derive(Debug, Default, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct Settings {
    pub listen: Option<SocketAddr>,
    pub timeout: Option<SignedDuration>,
}

let settings = toml::from_str::<Settings>(text)?;
```

- Keep file loading optional for a command that also runs without configuration
- When several errors can occur in one source, `toml::de::DeTable::parse_recoverable` returns the table and every parse error. Keep the file with its borrowed values and byte spans. `yoke::Yoke` can own both when the document must outlive the read
- Merge tables by key where the contract calls for it. A scalar or array replaces the entire earlier value, including any descendant origins
- Follow `serde_path_to_error` through the parsed values only when a diagnostic needs a location. Never parse again or build a second tree for diagnostics

## [06]-[ADDRESSES]

Addresses resolve from their whole text, and each resolved address keeps every field its family holds:
- `Authority::host()` keeps IPv6 brackets (`[::1]`) `getaddrinfo` refuses in a `(host, port)` pair, and `lookup_host` takes `format!("{host}:{port}")`
- Ports an authority omits come from `port_u16().unwrap_or(port)`, the caller passing the scheme's or service's port
- Port changes take `set_port` on the owned address, as `SocketAddr::new(ip, port)` drops an IPv6 address's `flowinfo` and `scope_id`

## [07]-[ENTRY_POINT]

`main` parses arguments, builds a runtime, runs the composed effect once, and reports its failure:

```rust
fn main() -> ExitCode {
    let args = Args::parse();
    Builder::new_current_thread().enable_all().build()
        .map_err(Failure::Runtime)
        .and_then(|runtime| runtime.block_on(run(args)))
        .map_or_else(
            |error| writeln!(io::stderr().lock(), "{}", Report::new(&error))
                .map_or_else(ExitCode::from, |()| error.into()),
            |()| ExitCode::Ok,
        )
}
```

`run` returns `Result<(), Failure>`. Map typed failures to `sysexits::ExitCode` at the entry point and report their source chain through `error_reporter::Report`.

- `Args::parse` exits 2 on a usage error and 0 after `--help` or `--version` before the runtime builds, where `#[tokio::main]` builds it first
- Use the first accumulated failure's status when a command reports an ordered batch. For a child process use `status.exit_ok()?`, or include `status` and captured output in the invocation error
- Failed report writes exit with their own status through `sysexits`'s `From<io::Error>`
- Terminal modes a program sets (raw, alternate screen) end in a `Drop` guard and a panic hook, the hook alone running under `panic = "abort"`
- `panic::update_hook(|previous, info| { <release>; previous(info) })` (`panic_update_hook`) runs `<release>` ahead of the previous hook

## [08]-[OUTPUT]

Stdout holds what another program reads through `Serialize`, text a person reads renders through `Display`, and records stream as JSON Lines:

```rust
pub fn written<W, T>(out: W, records: impl IntoIterator<Item = T>) -> io::Result<()>
where
    W: Write,
    T: Serialize,
{
    let mut out = BufWriter::new(out);
    records.into_iter().try_for_each(|record| writeln!(out, "{}", serde_json::to_string(&record)?))?;
    out.flush()
}
```

`written(io::stdout().lock(), records)` writes one line per record. The process decides whether a reader closing the pipe counts as success. A file export can propagate the same error.

- `print!`, `println!`, and `eprintln!` panic once a reader closes the stream, and `writeln!` on a locked handle returns `io::ErrorKind::BrokenPipe`
- `serde_json::to_writer` writes a refused record's prefix before it fails, and `to_string` refuses a record before any of it is written
- `Stdout` flushes at each newline even into a pipe, and bulk output wraps its lock in `BufWriter` and calls `flush`, a dropped one losing its error
- `serde_json::Error` converts through `io::Error::from`, an I/O cause returning its own `io::Error` and a refused value `InvalidData`

## [09]-[FILES]

Files replaced whole are written beside their target and renamed over it, and a reader sees one whole file, old or new:

```rust
pub fn replaced(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let target = path::absolute(path)?;
    let folder = target.parent().ok_or(io::ErrorKind::InvalidInput)?;
    let mut staged = NamedTempFile::new_in(folder)?;
    staged.write_all(bytes)?;
    staged.as_file().sync_all()?;
    staged.persist(&target)?;
    cfg_select! {
        unix => fs_err::File::open(folder)?.sync_all(),
        _ => Ok(()),
    }
}
```

`new_in(folder)` keeps the rename on one filesystem, and `path::absolute` gives a bare name (`a.json`) its working folder, where `parent` yields an empty path the folder sync fails to open:
- Sync the file before publication. On Unix filesystems supporting directory synchronization, sync the parent after the rename. A failure at that step can leave the new file visible
- `fs_err` names the path in each `io::Error`, where `std::fs` names none
- Temporary files hold mode `0o600`, and a target others read takes `as_file().set_permissions` before `persist`
- `persist_noclobber` refuses an existing target, and `PersistError` returns its file beside its `io::Error` for a retry, `?` keeping the error alone
- Async callers run the whole replacement in one `spawn_blocking` closure

Locks belong to the open file that took them, and `File::try_lock` reports another holder as `TryLockError::WouldBlock`:

```rust
pub fn locked(path: &Path) -> io::Result<Option<fs_err::File>> {
    let file = fs_err::OpenOptions::new().write(true).create(true).truncate(false).open(path)?;
    match file.try_lock() {
        Ok(()) => Ok(Some(file)),
        Err(TryLockError::WouldBlock) => Ok(None),
        Err(TryLockError::Error(source)) => Err(source),
    }
}
```

Dropping a file releases its lock, and `truncate(false)` keeps a second opener from emptying a file the holder wrote:
- Each open `File` holds its own lock, and a second open in one process meets `WouldBlock` as another process does
- `lock` blocks until its holder releases, and async code runs it in `spawn_blocking`
- Locks are advisory on Unix (`flock`), and a process opening the file without a lock reads and writes it freely

Indexed containers rewritten with one member replaced find that member once through the container's index (`ZipArchive::index_for_name`), in place of a name match per entry, reading its `options()` once beside it:
- Copy passes walk indices, writing the replacement at the found index and copying every other entry through `by_index_raw` and `raw_copy_file`
- `raw_copy_file` moves an entry's compressed bytes with no decompression, and the replacement alone compresses under the options read

## [10]-[UNSAFE_INTERFACES]

Give unsafe operations the shortest scope that holds the required proof. Expose a safe operation when its constructor and borrows establish every precondition. Put obligations a caller must uphold in the `# Safety` contract of the unsafe entry point.

- Derive a raw slice's lifetime from a borrowed owner or a scoped callback. Construct it only over one live allocation with proper alignment, valid initialized elements and a byte length at most `isize::MAX`. Respect shared immutability or exclusive access for that entire borrow. Decode a foreign null-and-zero representation as an empty Rust slice before constructing any reference
- Keep uninitialized storage in `MaybeUninit<T>` or `Vec::spare_capacity_mut`. Advance the initialized prefix only after each successful write. On error or unwind, an owning guard drops precisely that prefix. For clone or copy from a slice, use `write_clone_of_slice` or `write_copy_of_slice` on the spare slice
- Transfer a vector as its raw parts and allocator together when a boundary needs ownership. Reconstruction must preserve the original allocation layout, capacity, allocator and initialized length, and leave exactly one owner. Derive an adjusted address with `with_addr` or `map_addr` on the originating pointer to preserve provenance
- A safe owner must remain sound if a caller forgets a guard or unwinds. `Send` requires safe ownership transfer and destruction on the receiving thread. `Sync` requires every operation available through shared access to respect the resource's thread contract
