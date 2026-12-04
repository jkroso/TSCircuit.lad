# Parametric LED Indicator Bar

Edit or drag any number in the **Design Inputs** sheet below to resize the PCB, add or remove LED channels, and recalculate the current-limiting resistors live. Switch between **PCB**, **Schematic**, **Assembly**, and **3D** views at the bottom of the board, click any part to inspect or drag it, or press `⌘E` to inspect the raw source.

## Design Inputs

```sheet
leds =      10
pitch =     9mm
height =    1/2inch
width =     leds * pitch
vcc =       3.3V
target_ma = 10mA
```

## Circuit Board

```tscircuit
export default ({
  width = 54,
  height = 22,
  leds = 4,
  pitch = 9,
  vcc = 5,
  target_ma = 10,
}: {
  width?: number
  height?: number
  leds?: number
  pitch?: number
  vcc?: number
  target_ma?: number
}) => {
  const vf = 2.0
  const ohms = Math.max(100, Math.round((vcc - vf) / (target_ma / 1000)))
  const resistance = `${ohms}ohm`
  const leftEdge = -width / 2 + 10
  const rightEdge = width / 2 - 4
  const maxSpan = Math.max(0, rightEdge - leftEdge)
  const step = leds > 1 ? Math.min(pitch, maxSpan / (leds - 1)) : 0
  const span = Math.max(0, (leds - 1) * step)
  const startX = leftEdge + (maxSpan - span) / 2

  return (
    <board width={width} height={height} title="LED Bar" routeRemaining={true}>
      <pinheader
        name="J1"
        pinCount={2}
        footprint="pinrow2"
        pcbX={-width / 2 + 4}
        pcbY={2}
        schX={-8}
        schY={0} pcbRotation="-45deg"
      />
      <capacitor
        name="C1"
        capacitance="100nF"
        footprint="0402"
        pcbX={-width / 2 + 4}
        pcbY={-5}
        schX={-5.5}
        schY={-3} pcbRotation={0} layer="top"
      />
      <trace from=".C1 > .pin1" to=".J1 > .pin1" />
      <trace from=".C1 > .pin2" to=".J1 > .pin2" />

      {Array.from({ length: Math.max(0, Math.round(leds)) }, (_, i) => {
        const x = startX + i * step
        const sx = -2.5 + i * 3.5
        return (
          <group key={i} pcbX={x} schX={sx}>
            <resistor
              name={`R${i + 1}`}
              resistance={resistance}
              footprint="0402"
              pcbX={0}
              pcbY={-4}
              schX={0}
              schY={2}
            />
            <led
              name={`D${i + 1}`}
              color="green"
              footprint="0603"
              pcbX={0}
              pcbY={4}
              schX={0}
              schY={-2}
            />
            <trace from={i === 0 ? ".J1 > .pin1" : `.R${i} > .pin1`} to={`.R${i + 1} > .pin1`} />
            <trace from={`.R${i + 1} > .pin2`} to={`.D${i + 1} > .pin1`} />
            <trace from={`.D${i + 1} > .pin2`} to={i === 0 ? ".J1 > .pin2" : `.D${i} > .pin2`} />
          </group>
        )
      })}
    </board>
  )
}
```

Board size: !`led_bar.width` × !`led_bar.height` (!`led_bar.area`, !`led_bar.layers`-layer FR4) with !`led_bar.parts` parts, !`led_bar.traces` routed traces, and !`led_bar.pads` pads.

## Bill of Materials

The circuit board gives this table its parts, so a change to **leds** adds or takes away resistors and LEDs here too.

```filter
from: Circuit Board
show: Qty, Parts, Type, Value
```

## Power & Production Estimate

```sheet
Batch size =         25
PCB rate =           0.18AUD/cm^2
Part cost =          0.14AUD
Placement per pad =  0.02AUD
Total current =      leds * target_ma
Total power =        convert(W, vcc * Total current)
PCB per board =      led_bar.area * PCB rate
Parts per board =    led_bar.parts * Part cost
Assembly per board = led_bar.pads * Placement per pad
Unit cost =          PCB per board + Parts per board + Assembly per board
Batch total =        Unit cost * Batch size
```
