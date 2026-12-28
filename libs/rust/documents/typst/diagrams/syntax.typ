// --- [TEXT] ----------------------------------------------------------------------------

#let label(value) = {
  str(value)
    .replace(regex("[#%&\";:<>|]"), match => "#" + str(match.text.to-unicode()) + ";")
    .replace(regex("\r\n?|\n"), "<br/>")
}

#let quoted(value) = "\"" + label(value) + "\""

#let items(value) = if type(value) == array { value } else if value == none { () } else { (value,) }

#let orientation(value, prefix: "direction") = if value != auto and value != none {
  let names = ((ltr, "LR"), (rtl, "RL"), (ttb, "TB"), (btt, "BT"))
  prefix + " " + if type(value) == str { value } else { names.find(pair => pair.first() == value).last() }
}

#let styling(directive, id, fields) = if fields != (:) {
  let css(value) = if type(value) == color { value.to-hex() } else if type(value) == array {
    value.map(css).join(" ")
  } else { str(value) }
  directive + " " + id + " " + fields.pairs().map(((key, value)) => key + ":" + css(value)).join(",")
}

// --- [SOURCE] --------------------------------------------------------------------------

#let source(declaration, lines, title: none, description: none, config: (:), accessibility: true) = {
  let options = (:
    ..if title == none { (:) } else { (title: title) },
    ..if accessibility or description == none { (:) } else { (description: description) },
    ..if config == (:) { (:) } else { (config: config) },
  )
  (
    if options != (:) { "---\n" + yaml.encode(options).trim() + "\n---" },
    declaration,
    if accessibility and title != none { "accTitle: " + label(title) },
    if accessibility and description != none { "accDescr: " + label(description) },
    lines,
  ).flatten().filter(line => line != none).join("\n")
}
