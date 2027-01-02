# [TYPES]

## [01]-[KEY_TABLES]

Tables keyed by an enum deriving `Enum` and filled from a partial source come from `EnumMap::try_from_fn`, holding a value for every key or refusing with the key the source lacks:

```rust
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Enum)]
pub enum Zone {
    Domestic,
    Continental,
    Overseas,
}

pub fn tariff(quotes: &BTreeMap<Zone, Decimal>) -> Result<EnumMap<Zone, Decimal>, OrderError> { EnumMap::try_from_fn(|zone| quotes.get(&zone).copied().ok_or(OrderError::Unquoted { zone })) }
```

Indexing a built table (`tariff[zone]`) has no absent case, and values no input decides are one `match` over the key with no table.

## [02]-[CONSTRAINED_VALUES]

Integer ranges with literal bounds are a `bounded_integer` type written at each use (`rating: BoundedU8<1, 5>`), and rules no `bounded_integer` or `typed_floats` type states take `nutype`:

```rust
#[nutype(
    sanitize(trim, lowercase),
    validate(not_empty, predicate = |text: &str| text.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')),
    derive(Debug, Clone, PartialEq, Eq, Hash, Display, AsRef, FromStr)
)]
pub struct Slug(String);
```

`nutype` and `bounded_integer` generate each constructor and its refusal:
- `Slug::try_new` and derived `FromStr` trim and lowercase before they validate. `SlugError` names the rule that refused the value
- `BoundedU8::<1, 5>::new` returns `Option` for a run-time value
- `bounded_integer`'s `serde1` feature refuses an out-of-range value on decode, and `schemars1` writes both bounds into a derived schema

## [03]-[IDENTITIES]

Numeric identities are one type whose parameter names the entity:

```rust
#[derive_where(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
#[derive(Serialize, Deserialize)]
#[repr(transparent)]
#[serde(transparent, bound = "")]
pub struct Id<T>(NonZero<u64>, PhantomData<fn() -> T>);
```

`Id<Order>` passed where `Id<Customer>` belongs fails to compile:
- `derive_where` and `bound = ""` add no bound on `T`
- `repr(transparent)` preserves the documented `Option` niche of `NonZero<u64>`. A decoded zero is refused
- The function marker records a type association without modeling ownership of `T`. Use an invariant marker when a coercion between parameters would violate a type-indexed invariant

Identities printing their kind are one type over a `ConstParamTy` enum, and one `Display` and `FromStr` serve every kind:

```rust
#[derive(Debug, Clone, Copy, PartialEq, Eq, ConstParamTy, strum::Display, EnumString)]
#[strum(serialize_all = "lowercase")]
pub enum Kind {
    Order,
    Customer,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, derive_more::Display, SerializeDisplay, DeserializeFromStr)]
#[display("{KIND}:{name}")]
pub struct Handle<const KIND: Kind> {
    pub name: Name,
}

impl<const KIND: Kind> FromStr for Handle<KIND> {
    type Err = OrderError;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        let (kind, name) = s.split_once(':').ok_or(OrderError::Unkinded)?;
        let found = kind.parse::<Kind>()?;
        (found == KIND).ok_or(OrderError::Kind { expected: KIND, found })?;
        Ok(Self { name: Name::try_new(name)? })
    }
}
```

`Name` is a `nutype` over `String` refusing an empty name or one holding `:`, and crate error `OrderError` takes `NameError` and strum's `ParseError` through `#[from]`:
- `order:a1` read as `Handle<{ Kind::Customer }>` is refused as `Kind { expected: Customer, found: Order }`, both sides typed
- One `serialize_all` rule states the text `Display` writes and `EnumString` reads
- `SerializeDisplay` and `DeserializeFromStr` write a handle as its text and read it through `from_str`

UUID identities are `TypedUuid<T>` of `newtype-uuid`, each entity stating its tag:

```rust
impl TypedUuidKind for Parcel {
    fn tag() -> TypedUuidTag { const { TypedUuidTag::new("parcel") } }
}
```

`Parcel` holds `id: TypedUuid<Self>`, and a `TypedUuid<Route>` passed in its place fails to compile:
- `Debug` text and parse refusals print the tag, and `Display` and `serde` write the UUID alone
- `TypedUuid::<Parcel>::new_v7` takes the `uuid::Timestamp` that `from_unix(&context, seconds, nanos)` builds from a caller's instant
- `ContextV7` of the caller orders identifiers created within one millisecond

| [INDEX] | [FOUND]                                                         | [REBUILD]                                                            |
| :-----: | :-------------------------------------------------------------- | :------------------------------------------------------------------- |
|  [01]   | `impl_typed_uuid_kinds!` emitting `<Name>Kind` and `<Name>Uuid` | Entity implementing `TypedUuidKind`, `TypedUuid<Parcel>` at each use |

## [04]-[STAGE_TYPES]

`resolved` fills a job's retry policy. With `type_changing_struct_update`, the unchanged fields move into the result.

```rust
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Job<R = Option<Retry>> {
    pub name: String,
    pub command: Vec<String>,
    pub env: BTreeMap<String, String>,
    pub retry: R,
}

#[must_use]
pub fn resolved(fallback: Retry, stated: Job) -> Job<Retry> { Job { retry: stated.retry.unwrap_or(fallback), ..stated } }
```

`Job` names a stated record wherever a decoder or a caller writes it, and `Job<Retry>` a resolved one, read with no `None` arm. Each further field a later stage decides takes a parameter of its own (`Job<R = Option<Retry>, H = Option<HostId>>`).

## [05]-[TYPESTATE]

Keep shared fields on the record. Put each transition on its source state so the event determines the result type.

```rust
#[derive(Debug, Clone, From, TryInto)]
pub enum State {
    Draft,
    Placed(Placed),
    Paid(Paid),
}

#[derive(Debug, Clone)]
pub struct Order<S = State> {
    pub id: Id<Order>,
    pub lines: NEVec<Line>,
    pub mut(self) state: S,
}

impl Order<Placed> {
    #[must_use]
    pub fn pay(self, receipt: Receipt) -> Order<Paid> {
        Order { state: Paid { placed: self.state.at, receipt }, ..self }
    }
}

impl Order {
    pub fn narrowed<T>(self) -> Result<Order<T>, Self>
    where T: TryFrom<State, Error = TryIntoError<State>> {
        match T::try_from(self.state) {
            Ok(state) => Ok(Order { state, ..self }),
            Err(refused) => Err(Order { state: refused.input, ..self }),
        }
    }
}
```

`stored.narrowed::<Placed>().map(|placed| placed.pay(receipt))` returns a paid order or the original order.

- Persist the sum when storage accepts every stage. Narrow once when dispatching a state-specific operation
- Payment consumes `Order<Placed>` and returns an order holding the paid state's receipt. `narrowed` returns the original order on refusal, recovering the state from the error's `input` field
- For a fallible transition, keep access to the source state on a retryable failure, either by borrowing until commit or by returning the consumed state with the error

## [06]-[PERSISTENT_COLLECTIONS]

`imbl` transitions (`update`, `alter`, `without`) return a successor sharing each node off the changed path, derived values updating through `diff`:

```rust
#[must_use]
pub fn retotal(total: Decimal, before: &OrdMap<Sku, Decimal>, after: &OrdMap<Sku, Decimal>) -> Option<Decimal> {
    before.diff(after).try_fold(total, |total, change| match change {
        DiffItem::Add(_, added) => total.checked_add(*added),
        DiffItem::Update { old: (_, old), new: (_, new) } => total.checked_sub(*old)?.checked_add(*new),
        DiffItem::Remove(_, removed) => total.checked_sub(*removed),
    })
}
```

`diff` skips each subtree both versions share by pointer, and a total, index, or view updates at the cost of changed entries alone:
- `alter` passes a key's present value to its closure and returns a successor in one call, a `None` from the closure removing the key
- Versions kept in a `Vector` hold an undo history at the cost of changed paths

## [07]-[ARENAS]

Records referring to each other go in an arena owning every record, references are keys, and a graph an algorithm reads derives from the arena:

```rust
new_key_type! {
    pub struct HubKey;
}

#[must_use]
pub fn network(hubs: &SlotMap<HubKey, Hub>) -> DiGraphMap<HubKey, &Link> {
    DiGraphMap::from_edges(hubs.iter().flat_map(|(from, hub)| hub.links.iter().filter(|(to, _)| hubs.contains_key(*to)).map(move |(to, link)| (from, *to, link))))
}
```

`Hub` holds its outgoing `links` as `(HubKey, Link)` pairs:
- Keys outliving their hub fail `get` and `contains_key` in place of naming a hub that reused their slot
- `network` leaves out links to removed hubs and hubs with no link, and edges borrow each `Link` from the arena with no record copied
- `toposort(&graph, None)` orders linked hubs or returns a `Cycle` naming a hub on one
- `SecondaryMap<HubKey, V>` holds a column a stage computes over a borrowed arena (a layout, a load), and one its owner keeps is a `Hub` field
