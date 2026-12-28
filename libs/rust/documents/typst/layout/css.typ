// --- [OPERATIONS] ----------------------------------------------------------------------

#let dimension(value, unit: "%") = {
  let number(value) = str(value).replace("−", "-")
  let value = value + 0pt + 0%
  let points = value.length.to-absolute().pt()
  let ratio = number(value.ratio / 1%) + unit
  if value.ratio == 0% { number(points) + "pt" }
  else if points == 0 { ratio }
  else {
    let op = if points < 0 { " - " } else { " + " }
    "calc(" + ratio + op + str(calc.abs(points)) + "pt)"
  }
}

#let direction() = if text.dir == rtl { "rtl" } else { "ltr" }
