# [TYPES]

## [01]-[CARDINALITY]

`Payment` holds one variant per state an order's payment reaches:

```rust
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Payment {
    Unpaid,
    Paid { at: Timestamp },
    Refunded { at: Timestamp, refund: Refund },
}
```

`T` counts instants and `R` refunds:
- `Payment` counts `1 + T + T × R` values, each one a state
- `paid: bool` beside an `Option` instant and an `Option` refund counts `2 × (1 + T) × (1 + R)`, a paid order with no instant among them

Key sets are an enum deriving `Enum`, and `EnumMap::try_from_fn` builds a table holding a value for every key or names the key its source lacks:

```rust
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Enum)]
pub enum Zone {
    Domestic,
    Continental,
    Overseas,
}

pub fn tariff(quotes: &BTreeMap<Zone, Decimal>) -> Result<EnumMap<Zone, Decimal>, TariffError> { EnumMap::try_from_fn(|zone| quotes.get(&zone).copied().ok_or(TariffError::Unquoted { zone })) }
```

Indexing a built table (`tariff[zone]`) has no absent case, and values no input decides are one `match` over the key with no table.

## [02]-[CONSTRAINED_VALUES]

Rules beyond a literal integer range take `nutype`, and a literal range is its `bounded_integer` type at each use (`rating: BoundedU8<1, 5>`):

```rust
#[nutype(
    sanitize(trim, lowercase),
    validate(not_empty, len_char_max = 254, predicate = |text: &str| text.contains('@')),
    derive(Debug, Clone, PartialEq, Eq, Hash, Display, AsRef, FromStr)
)]
pub struct Email(String);
```

`nutype` and `bounded_integer` generate each constructor and its refusal:
- `Email::try_new` and derived `FromStr` trim and lowercase before they validate
- `EmailError` holds one variant per validator (`NotEmptyViolated`, `LenCharMaxViolated`, `PredicateViolated`)
- `BoundedU8::<1, 5>::new` returns `Option`, and `BoundedU8::<1, 5>::const_new::<6>()` fails to compile
- `serde1` refuses an out-of-range value on decode, and `schemars1` writes both bounds into a derived schema

## [03]-[IDENTITIES]

Numeric identities are one type whose parameter names the entity:

```rust
#[derive_where(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
#[derive(Serialize, Deserialize)]
#[serde(transparent, bound = "")]
pub struct Id<T>(NonZero<u64>, PhantomData<fn() -> T>);
```

`Id<Order>` passed where `Id<Customer>` belongs fails to compile:
- `derive_where` and `bound = ""` add no bound on `T`
- `Option<Id<T>>` takes 8 bytes through the niche of `NonZero`, and a decoded 0 is refused

Identities printing their kind are one type over a `ConstParamTy` enum, and one `Display` and `FromStr` serve every kind:

```rust
#[derive(Debug, Clone, Copy, PartialEq, Eq, ConstParamTy, strum::Display, IntoStaticStr)]
#[strum(serialize_all = "lowercase", const_into_str)]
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
    type Err = HandleError;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s.split_once(':') {
            Some((kind, name)) if kind == KIND.into_str() => Ok(Self { name: Name::try_new(name)? }),
            Some(_) | None => Err(HandleError::Kind { expected: KIND, found: s.to_owned() }),
        }
    }
}
```

`Name` is a `nutype` over `String` refusing an empty name or one holding `:`, and `HandleError` holds its `NameError` through `#[from]`:
- `order:a1` read as `Handle<{ Kind::Customer }>` is refused with the kind it expected and the text it found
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

## [04]-[STAGE_TYPES]

`resolved` fills a stated job's retry, and struct update under `type_changing_struct_update` copies the other fields:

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

Records hold what every state shares over a parameter defaulting to the sum of states, and each transition is one `From` impl over a state and its event:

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
    pub state: S,
}

impl<S> Order<S> {
    pub fn advanced<E, T>(self, event: E) -> Order<T>
    where T: From<(S, E)> {
        Order { state: (self.state, event).into(), ..self }
    }

    pub fn narrowed<T>(self) -> Result<Order<T>, T::Error>
    where T: TryFrom<S> {
        Ok(Order { state: self.state.try_into()?, ..self })
    }
}

impl From<(Placed, Receipt)> for Paid {
    fn from((Placed { at }, receipt): (Placed, Receipt)) -> Self { Self { placed: at, receipt } }
}
```

`Placed { at }` and `Paid { placed, receipt }` are the state records, and `stored.narrowed::<Placed>()?.advanced(receipt)` returns an `Order<Paid>`:
- `advanced` accepts each pair an impl joins, and a paid order has no successor
- `narrowed` refuses an order in another state with `derive_more`'s `TryIntoError`, its `input` the state it held
- Operations valid in one state take its type alone (`fn refund(order: &Order<Paid>, ..)`)
- Stores and consumers reading the state at each use hold `Order`, its default `State` matched once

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
- Versions sharing a root diff empty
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
    let edges = hubs.iter().flat_map(|(from, hub)| hub.links.iter().map(move |(to, link)| (from, *to, link)));
    DiGraphMap::from_edges(edges.filter(|(_, to, _)| hubs.contains_key(*to)))
}
```

`Hub` holds its outgoing `links` as `(HubKey, Link)` pairs:
- Keys outliving their hub fail `get` and `contains_key` in place of naming a hub that reused their slot
- `network` leaves out links to removed hubs, and edges borrow each `Link` from the arena with no record copied
- `Bfs::new(&graph, origin).iter(&graph)` walks hubs reachable from `origin` through `Walker`
- `toposort(&graph, None)` orders linked hubs or returns a `Cycle` naming a hub on one
- `SecondaryMap<HubKey, V>` holds a column computed later (a layout, a load) without widening `Hub`
