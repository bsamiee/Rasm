#let entities = {
  import "syntax.typ": label, orientation, quoted, source, styling

  // --- [OPERATIONS] --------------------------------------------------------------------

  // --- [FORMATTING]

  let word(value) = "`" + label(value).replace("`", "#96;") + "`"
  let indexed(names) = names.map(name => (name, true)).to-dict()
  let nullable(table, name) = name not in table.primary and table.fields.at(name).at("nullable", default: false)

  let count((minimum, maximum), left: false) = {
    let inner = ("o", "|").at(minimum)
    let outer = ("|", if left { "}" } else { "{" }).at((1, none).position(it => it == maximum))
    if left { outer + inner } else { inner + outer }
  }

  let relation(
    tables,
    from,
    to,
    from-cardinality: (1, 1),
    to-cardinality: (1, 1),
    identifying: false,
    label: "",
  ) = {
    let link = if identifying { "--" } else { ".." }
    (
      tables.at(from).id,
      count(from-cardinality, left: true) + link + count(to-cardinality),
      tables.at(to).id,
      ":",
      quoted(label),
    ).join(" ")
  }

  // --- [DECLARATIONS]

  let normalize-tables(tables) = tables.pairs().enumerate().map(((index, (key, table))) => {
    let table = (
      label: key,
      fields: (:),
      primary: (),
      unique: (),
      references: (),
      group: none,
      style: (:),
    ) + table
    (
      key,
      table + (
        id: "e" + str(index),
        unique-keys: table.unique + (table.primary,),
        primary: indexed(table.primary),
        unique: indexed(table.unique.flatten()),
      ),
    )
  }).to-dict()

  let declare-tables(tables) = tables.values().map(table => {
    let foreign = indexed(table.references.map(it => it.fields).flatten())
    let attributes = table.fields.pairs().map(((name, field)) => {
      let markers = (
        if name in table.primary { "PK" },
        if name in foreign { "FK" },
        if name in table.unique { "UK" },
      ).filter(it => it != none)
      let annotation = field.at("comment", default: none)
      (
        word(field.type) + if nullable(table, name) { "?" } else { "" },
        word(field.at("label", default: name)),
        if markers.len() > 0 { markers.join(", ") },
        if annotation != none { quoted(annotation) },
      ).filter(it => it != none).join(" ")
    })
    let header = table.id + "[" + quoted(table.label) + "]"
    (
      group: table.group,
      declaration: if attributes.len() > 0 { (header + " {", attributes, "}") } else { header },
    )
  })

  let group-sections(declarations, groups) = {
    let members = declarations.filter(it => it.group != none)
    let ordered = members.sorted(key: it => it.group)
    let boundaries = ordered.windows(2).enumerate(start: 1)
      .filter(((_, (left, right))) => left.group != right.group)
      .map(pair => pair.first())
    let grouped = ((0,) + boundaries + (ordered.len(),)).windows(2)
      .filter(((start, end)) => start < end)
      .map(((start, end)) => (
        ordered.at(start).group,
        ordered.slice(start, end).map(it => it.declaration),
      )).to-dict()
    let groups = groups + members.filter(it => it.group not in groups).map(it => (it.group, (:))).to-dict()
    groups.pairs().enumerate().map(((index, (key, group))) => {
      let id = "g" + str(index)
      (
        "subgraph " + id + " [" + quoted(group.at("label", default: key)) + "]",
        orientation(group.at("direction", default: auto)),
        grouped.at(key, default: ()),
        "end",
        styling("style", id, group.at("style", default: (:))),
      )
    })
  }

  // --- [EMISSION]

  let table-references(tables) = tables.pairs().map(((key, table)) => table.references.map(reference => {
    let columns = indexed(reference.fields)
    let optional = reference.fields.any(name => nullable(table, name))
    let unique = table.unique-keys.any(key => key.len() > 0 and key.all(name => name in columns))
    relation(
      tables, reference.table, key,
      from-cardinality: (if optional { 0 } else { 1 }, 1),
      to-cardinality: (0, if unique { 1 } else { none }),
      identifying: reference.fields.all(name => name in table.primary),
      label: reference.at("label", default: ""),
    )
  }))

  let entities(tables, relations, groups: (:), direction: auto, ..options) = {
    let tables = normalize-tables(tables)
    let declarations = declare-tables(tables)
    let sections = group-sections(declarations, groups)

    source(
      "erDiagram",
      (
        orientation(direction),
        declarations.filter(it => it.group == none).map(it => it.declaration),
        sections,
        tables.values().map(table => styling("style", table.id, table.style)),
        table-references(tables),
        relations.map(((from, to, ..options)) => relation(tables, from, to, ..options)),
      ),
      ..options,
    )
  }

  // --- [EXPORTS] -----------------------------------------------------------------------

  entities
}
