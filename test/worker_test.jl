@use Test: @test, @testset
@use "../engine" => Engine
@use "../model" CircuitResult ParamSpec ComponentInfo

const SAMPLE_TSX = """
export default ({ width = 32, leds = 2, resistance = "1k" }: { width?: number; leds?: number; resistance?: string }) => (
  <board width={width} height={20} title="Blinky">
    {Array.from({ length: leds }, (_, i) => (
      <group key={i} pcbX={-6 + i * 12}>
        <resistor name={`R\${i + 1}`} resistance={resistance} footprint="0402" pcbY={-3} schX={-3 + i * 6} schY={2} />
        <led name={`D\${i + 1}`} color="red" footprint="0603" pcbY={3} schX={-3 + i * 6} schY={-2} />
        <trace from={`.R\${i + 1} > .pin1`} to={`.D\${i + 1} > .pin1`} />
        <trace from={`.R\${i + 1} > .pin2`} to="net.VCC" />
        <trace from={`.D\${i + 1} > .pin2`} to="net.GND" />
      </group>
    ))}
  </board>
)
"""

const BARE_JSX = """
<board width="26mm" height="16mm">
  <resistor name="R1" resistance="470ohm" footprint="0402" pcbX={-4} pcbY={0} schX={-3} schY={0} />
  <capacitor name="C1" capacitance="100nF" footprint="0402" pcbX={4} pcbY={0} schX={3} schY={0} />
  <trace from=".R1 > .pin2" to=".C1 > .pin1" />
</board>
"""

try
  @testset "lazy startup" begin
    Engine.stop_worker!()
    @test !Engine.running()
    @test Engine.find_js_runtime() !== nothing
    @test Engine.deps_installed()
    @test !Engine.running()
  end

  @testset "compile parameterized TSX & bare JSX" begin
    res = Engine.compile_sync(SAMPLE_TSX)
    @test Engine.running()
    @test res isa CircuitResult
    @test res.ok
    @test res.title == "Blinky"
    @test res.board !== nothing
    @test res.board.width ≈ 32.0 atol=0.1
    @test res.board.height ≈ 20.0 atol=0.1
    @test length(res.params) == 3
    @test [p.name for p in res.params] == ["width", "leds", "resistance"]
    @test res.params[1].kind === :number && res.params[1].default_value == 32
    @test res.params[3].kind === :string && res.params[3].default_value == "1k"
    @test length(res.components) == 4
    @test occursin("<svg", res.pcb_svg)
    @test occursin("viewBox=", res.pcb_svg)
    @test res.pcb_transform !== nothing
    @test res.pcb_transform[1] > 5.0  # must parse width=..., not stroke-width=...
    @test occursin("<svg", res.schematic_svg)
    @test occursin("viewBox=", res.schematic_svg)
    @test res.schematic_transform !== nothing
    @test occursin("<svg", res.assembly_svg)
    @test res.assembly_transform !== nothing
    @test res.assembly_transform[1] > 5.0
    @test !isempty(res.bom)

    # Override parameters dynamically!
    res2 = Engine.compile_sync(SAMPLE_TSX; props=Dict("width" => 44, "leds" => 3, "resistance" => "470ohm"))
    @test res2.ok
    @test res2.board.width ≈ 44.0 atol=0.1
    @test length(res2.components) == 6
    @test any(c -> c.name == "R3" && occursin("470", c.value), res2.components)

    # Bare JSX snippet without `export default`
    bare = Engine.compile_sync(BARE_JSX)
    @test bare.ok
    @test bare.board.width ≈ 26.0 atol=0.1
    @test length(bare.components) == 2
    r1 = bare.components[findfirst(c -> c.name == "R1", bare.components)]
    @test r1.line == 2
    @test r1.span_end > r1.span_start
  end

  @testset "syntax error returns diagnostics without killing worker" begin
    bad = Engine.compile_sync("export default () => (<board width={")
    @test !bad.ok
    @test !isempty(bad.diagnostics)
    @test bad.diagnostics[1].severity === :error
    @test Engine.running()

    # Subsequent valid compile succeeds on same warm worker
    good = Engine.compile_sync(BARE_JSX)
    @test good.ok
    # CoreSVG-safe normalization: no fill="transparent", paint-order="stroke", or dominant-baseline left
    @test !occursin("fill=\"transparent\"", good.schematic_svg)
    @test !occursin("paint-order=\"stroke\"", good.schematic_svg)
    @test !occursin("dominant-baseline=", good.schematic_svg)
    @test !occursin("dominant-baseline=", good.pcb_svg)
  end

  @testset "3D GLB & file exports" begin
    glb = Engine.compile_glb_sync(BARE_JSX)
    @test length(glb) > 1000
    @test glb[1:4] == Vector{UInt8}("glTF")

    dir = mktempdir()
    try
      for (fmt, ext) in ((:svg, "pcb.svg"), (:sch_svg, "sch.svg"), (:glb, "board.glb"),
                         (:gerbers, "gerbers.zip"), (:kicad_pcb, "board.kicad_pcb"),
                         (:bom, "bom.csv"), (:json, "board.circuit.json"))
        wire_fmt = fmt === :sch_svg ? "schematic-svg" : String(fmt)
        out = joinpath(dir, ext)
        Engine.export_file_sync(BARE_JSX, out, wire_fmt)
        @test isfile(out)
        @test filesize(out) > 20
      end
      @test read(joinpath(dir, "board.glb"))[1:4] == Vector{UInt8}("glTF")
      @test occursin("kicad_pcb", read(joinpath(dir, "board.kicad_pcb"), String))
      @test occursin("R1", read(joinpath(dir, "bom.csv"), String))
    finally
      rm(dir; recursive=true, force=true)
    end
  end

  @testset "clean shutdown" begin
    Engine.stop_worker!()
    @test !Engine.running()
  end
finally
  Engine.stop_worker!()
end
