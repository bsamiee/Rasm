// --- [OPERATIONS] ----------------------------------------------------------------------

#let ports(choice, size, default: 50%) = {
  let sides = (left, right, top, bottom)
  let pair = type(choice) == array and choice.len() == 2 and choice.first() in sides and (
    type(choice.last()) in (ratio, length, relative, int, float, decimal)
  )
  let choices = if choice == auto { sides } else if pair or type(choice) != array { (choice,) } else { choice }
  choices.map(item => {
    let (side, value) = if type(item) == array { item } else { (item, default) }
    let span = if side in (left, right) { size.height } else { size.width }
    let distance = if type(value) in (int, float, decimal) { float(value) * span } else {
      let extent = value + 0pt + 0%
      extent.ratio * span + if extent.length.em == 0 { extent.length } else { extent.length.to-absolute() }
    }
    (side, calc.max(0pt, calc.min(span, distance)))
  })
}

#let route(boxes, from, to, clearance: 4pt, ..settings) = {
  sys.route(boxes, (from: from, to: to, ..settings.named()), clearance)
}
