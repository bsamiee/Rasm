(language, assets, body, alt: auto, fallback: auto, ..options) => {
  show raw.where(lang: language): diagram => {
    let source = diagram.text
    let asset = assets.at(source, default: none)
    if asset == none {
      if fallback == auto { diagram } else { fallback }
    } else {
      let description = if alt == auto { asset.alt } else { alt }
      let rendered = image(asset.data, alt: description, ..options, format: "svg")
      if diagram.block { rendered } else { box(rendered) }
    }
  }
  body
}
