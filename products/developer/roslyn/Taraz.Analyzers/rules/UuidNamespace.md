# [UUID_NAMESPACE]

`TRZ3034` reports when a name-based UUID call supplies a constant Guid that UUIDNext already exposes as an IANA namespace.

## [01]-[REPORTED]

```csharp
Guid id = Uuid.NewNameBased(new Guid("6ba7b810-9dad-11d1-80b4-00c04fd430c8"), host);
```

## [02]-[REBUILT]

```csharp
Guid id = Uuid.NewNameBased(Uuid.Namespace.DNS, host);
```

The namespace and name still produce the same UUID. Custom namespaces and names parsed at runtime retain their own source.
