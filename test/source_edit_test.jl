@use Test: @test, @testset
@use "../model" BoardInfo ComponentInfo
@use "../source_edit" slugify_name snap_coord format_num find_component_tag_span find_board_tag_span can_move_component rewrite_component_pcb_pos rewrite_component_sch_pos rewrite_component_rotation rewrite_component_value rewrite_board_size rewrite_param_default starter_circuit

const TEST_SRC = """
// Parametric board
export default ({
  width = 36,
  leds = 4,
  resistance = "1k",
  active = true,
}: { width?: number; leds?: number; resistance?: string; active?: boolean }) => (
  <board width="36mm" height="20mm" title="Test">
    <resistor name="R1" resistance={resistance} footprint="0402" pcbX={-5} pcbY={2} />
    <led name="D1" color="red" footprint="0603" />
  </board>
)
"""

@testset "slugify & snapping" begin
  @test slugify_name("LED Bar 2") == "led_bar_2"
  @test slugify_name("3.3V Regulator") == "c_3_3v_regulator"
  @test slugify_name("   ") == "circuit"
  @test snap_coord(3.26) == 3.5
  @test snap_coord(3.26; fine=true) == 3.3
  @test format_num(10.0) == "10"
  @test format_num(-3.5) == "-3.5"
end

@testset "surgical component position & rotation rewrites" begin
  r1 = ComponentInfo(name="R1", ftype="simple_resistor")
  d1 = ComponentInfo(name="D1", ftype="simple_led")

  @test can_move_component(TEST_SRC, r1)
  @test can_move_component(TEST_SRC, d1)

  moved = rewrite_component_pcb_pos(TEST_SRC, r1, 7.24, -4.76)
  @test moved !== nothing
  @test occursin("// Parametric board", moved)
  @test occursin("pcbX={7}", moved)
  @test occursin("pcbY={-5}", moved)
  @test occursin("resistance={resistance}", moved)

  # Inserting pcbX/pcbY when absent
  moved_d1 = rewrite_component_pcb_pos(TEST_SRC, d1, 3.3, -1.2; fine=true)
  @test moved_d1 !== nothing
  @test occursin("<led name=\"D1\" color=\"red\" footprint=\"0603\" pcbX={3.3} pcbY={-1.2} />", moved_d1)

  # Schematic coordinates
  moved_sch = rewrite_component_sch_pos(TEST_SRC, r1, -2.5, 1.5)
  @test moved_sch !== nothing
  @test occursin("schX={-2.5}", moved_sch)
  @test occursin("schY={1.5}", moved_sch)

  # Rotation & value
  rot = rewrite_component_rotation(TEST_SRC, r1, 90)
  @test rot !== nothing && occursin("pcbRotation={90}", rot)
  val = rewrite_component_value(TEST_SRC, d1, "green")
  @test val !== nothing && occursin("color=\"green\"", val)
end

@testset "board size & parameter default rewrites" begin
  board = BoardInfo(width=36.0, height=20.0)
  resized = rewrite_board_size(TEST_SRC, board, 48.0, 28.5)
  @test resized !== nothing
  # Preserves `"mm"` format on `<board width="36mm" height="20mm">`
  @test occursin("width=\"48mm\"", resized)
  @test occursin("height=\"28.5mm\"", resized)

  p1 = rewrite_param_default(TEST_SRC, "width", 50; kind=:number)
  @test p1 !== nothing && occursin("width = 50,", p1)

  p2 = rewrite_param_default(TEST_SRC, "resistance", "470ohm"; kind=:string)
  @test p2 !== nothing && occursin("resistance = \"470ohm\",", p2)

  p3 = rewrite_param_default(TEST_SRC, "active", false; kind=:boolean)
  @test p3 !== nothing && occursin("active = false,", p3)
end

@testset "starter circuit" begin
  s = starter_circuit("Power")
  @test occursin("title=\"Power\"", s)
  @test occursin("<board", s)
  @test occursin("<resistor", s)
  @test occursin("<led", s)
end
