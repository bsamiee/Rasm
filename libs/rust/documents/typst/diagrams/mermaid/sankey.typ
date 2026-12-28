// --- [OPERATIONS] ----------------------------------------------------------------------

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

  let points = transfers.map(transfer => transfer.edge).flatten()
  let field(name) = points.filter(point => name in point).map(point => (point.id, point.at(name))).to-dict()
  let names = field("label")
  let paints = field("color")
  let colors = config.at("sankey", default: (:)).at("nodeColors", default: (:))
  let nodes = field("key").pairs().map(((id, key)) => {
    let name = str(key)
    let caption = str(names.at(id, default: labels.at(name, default: name))).trim().replace(regex("\r\n?|\n"), " ")
    (id, (caption, paints.at(id, default: colors.at(name, default: none))))
  }).to-dict()

  let edges = transfers.map(transfer => (..transfer.edge.map(point => point.id), transfer.amount))
  sys.sankey(nodes, edges, (config: config, ..options.named()))
}
