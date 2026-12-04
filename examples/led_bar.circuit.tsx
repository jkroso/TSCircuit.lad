export default ({
  width = 50,
  leds = 4,
  vcc = 5,
  targetMa = 10,
}: {
  width?: number
  leds?: number
  vcc?: number
  targetMa?: number
}) => {
  const resistance = `${Math.max(100, Math.round((vcc - 2.0) / (targetMa / 1000)))}ohm`
  const span = Math.max(10, width - 16)
  const pitch = leds > 1 ? span / (leds - 1) : 0

  return (
    <board width={width} height={22} title="LED Bar" routeRemaining={true}>
      <pinheader name="J1" pinCount={2} footprint="pinrow2" pcbX={-width / 2 + 4} pcbY={0} schX={-8} schY={0} />
      {Array.from({ length: Math.max(0, Math.round(leds)) }, (_, i) => {
        const x = -span / 2 + i * pitch + 2
        const sx = -4 + i * 3.5
        return (
          <group key={i} pcbX={x} schX={sx}>
            <resistor name={`R${i + 1}`} resistance={resistance} footprint="0402" pcbX={0} pcbY={-4} schX={0} schY={2} />
            <led name={`D${i + 1}`} color="green" footprint="0603" pcbX={0} pcbY={4} schX={0} schY={-2} />
            <trace from={i === 0 ? ".J1 > .pin1" : `.R${i} > .pin1`} to={`.R${i + 1} > .pin1`} />
            <trace from={`.R${i + 1} > .pin2`} to={`.D${i + 1} > .pin1`} />
            <trace from={`.D${i + 1} > .pin2`} to={i === 0 ? ".J1 > .pin2" : `.D${i} > .pin2`} />
          </group>
        )
      })}
    </board>
  )
}
