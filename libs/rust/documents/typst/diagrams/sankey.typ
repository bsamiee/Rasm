#import "syntax.typ": source

#let sankey(rows, path: row => row.path, weight: row => row.weight, labels: (:), config: (:), ..options) = {
  let point(value) = {
    let point = if type(value) == dictionary { value } else { (key: value) }
    let stage = point.at("stage", default: none)
    point + (id: json.encode((stage, point.key), pretty: false))
  }
  let transfers = rows.map(row => {
    let edges = path(row).map(point).windows(2)
    let values = weight(row)
    let amounts = if type(values) == array { values } else { (values,) * edges.len() }
    edges.zip(amounts, exact: true).map(((edge, amount)) => (edge: edge, amount: amount))
  }).flatten()
  let nodes = transfers.map(transfer => transfer.edge).flatten()
  let points = nodes.map(point => (point.id, point.key)).to-dict()
  let field(name) = nodes.filter(point => name in point).map(point => (point.id, point.at(name))).to-dict()
  let names = field("label")
  let captions = points.pairs().map(((id, point)) => {
    let name = str(point)
    let caption = str(names.at(id, default: labels.at(name, default: name))).trim().replace(regex("\r\n?|\n"), " ")
    let escaped = caption.replace(regex("(?:[^ -~]|[#%&;=<>])[0-9]*"), match =>
      match.text.codepoints().map(char => "&#" + str(char.to-unicode())).join(),
    )
    (id, escaped)
  }).to-dict()
  let owners = captions.pairs().rev().map(((key, caption)) => (caption, key)).to-dict()
  let ids = captions.pairs().enumerate().map(((index, (key, caption))) => {
    let suffix = if caption == "" or owners.at(caption) != key {
      str(index, base: 2).codepoints().map(bit => ("&#08288", "&#08291").at(int(bit))).join()
    } else { "" }
    (key, caption + suffix)
  }).to-dict()
  let csv(key) = "\"" + ids.at(key).replace("\"", "\"\"") + "\""

  let ordered = transfers.enumerate().map(((index, transfer)) => (
    index: index, edge: transfer.edge.map(point => point.id), amount: transfer.amount,
  )).sorted(key: transfer => transfer.edge)
  let transitions = ordered.windows(2).enumerate()
    .filter(((_, (left, right))) => left.edge != right.edge)
    .map(((index, _)) => index + 1)
  let lines = ((0,) + transitions + (ordered.len(),)).windows(2)
    .filter(((start, end)) => start < end)
    .map(((start, end)) => {
      let group = ordered.slice(start, end)
      let (from, to) = group.first().edge
      let total = group.map(transfer => transfer.amount).sum()
      let number = [#total].text.replace("−", "-").replace("∞", "Infinity")
      (index: group.first().index, line: (csv(from), csv(to), number).join(","))
    }).sorted(key: transfer => transfer.index).map(transfer => transfer.line)

  let settings = config.at("sankey", default: (:))
  let colors = settings.at("nodeColors", default: (:))
  let paints = field("color")
  let mapped = points.pairs().map(((id, key)) => {
    let paint = paints.at(id, default: colors.at(str(key), default: none))
    (ids.at(id), if type(paint) == color { paint.to-hex() } else { paint })
  }).filter(((_, paint)) => paint != none).to-dict()
  let config = if mapped == (:) { config } else { config + (sankey: settings + (nodeColors: colors + mapped)) }
  source("sankey", lines, config: config, accessibility: false, ..options)
}
