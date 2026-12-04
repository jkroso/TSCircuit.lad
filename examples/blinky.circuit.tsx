export default ({
  width = 36,
  height = 22,
  resistance = "470ohm",
}: {
  width?: number
  height?: number
  resistance?: string
}) => (
  <board width={width} height={height} title="Blinky">
    <resistor
      name="R1"
      resistance={resistance}
      footprint="0402"
      pcbX={-6}
      pcbY={0}
      schX={-3}
      schY={0}
    />
    <led
      name="D1"
      color="red"
      footprint="0603"
      pcbX={4}
      pcbY={0}
      schX={2}
      schY={0}
    />
    <capacitor
      name="C1"
      capacitance="100nF"
      footprint="0402"
      pcbX={-1}
      pcbY={-5}
      schX={-0.5}
      schY={-3}
    />
    <pinheader
      name="J1"
      pinCount={2}
      footprint="pinrow2"
      pcbX={-13}
      pcbY={0}
      schX={-7}
      schY={0}
    />
    <trace from=".J1 > .pin1" to=".R1 > .pin1" />
    <trace from=".R1 > .pin2" to=".D1 > .pin1" />
    <trace from=".D1 > .pin2" to=".J1 > .pin2" />
    <trace from=".C1 > .pin1" to=".J1 > .pin1" />
    <trace from=".C1 > .pin2" to=".J1 > .pin2" />
  </board>
)
