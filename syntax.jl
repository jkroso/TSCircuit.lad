# Syntax highlighting vocabulary for TSCircuit (`.circuit`, `.tscircuit`, `tscircuit`, `circuit`).

const TSCIRCUIT_KEYWORDS = join((
  "export default import from const let var function return if else for while switch case break continue",
  "type interface as new typeof keyof readonly number string boolean void any unknown",
  "board group subcircuit resistor capacitor inductor diode led chip pinheader trace net via hole",
  "mountinghole silkscreentext silkscreenpath silkscreenrect silkscreencircle footprint smtpad platedhole",
  "crystal transistor mosfet switch pushbutton battery jumper connector potentiometer fuse testpoint",
  "schematicsheet schematicbox schematictext",
  "name title width height thickness layers material footprint resistance capacitance inductance color",
  "pinCount pinLabels connections from to pcbX pcbY pcbRotation schX schY schRotation layer",
  "manufacturerPartNumber supplierPartNumbers doNotPlace autorouter",
), " ")

const TSCIRCUIT_LITERALS = "true false null undefined top bottom fr4 red green blue yellow white mm mil inch"

"Build a `Ladder.Language` definition for TSCircuit TSX files and Markdown blocks."
tscircuit_language(Ladder) = Ladder.Language(TSCIRCUIT_KEYWORDS, TSCIRCUIT_LITERALS; comment="//", quotes="\"'`")

export TSCIRCUIT_KEYWORDS, TSCIRCUIT_LITERALS, tscircuit_language
