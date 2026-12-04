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

@use "../codes" amount attr_for code_from_attr
@use "../source_edit" component_attr_text rewrite_component_attr

@testset "the code of a field in the circuit's file" begin
  # Julia works out what the code comes to, in millimetres or degrees
  @test amount("1cm + 2mm", :length) ≈ 12
  @test amount("1/2inch", :length) ≈ 12.7
  @test amount("π/4*rad", :angle) ≈ 45
  @test amount("90", :angle) == 90
  @test amount("45°", :length) isa String
  @test amount("45deg", :angle) == amount("45degree", :angle) == amount("90degrees/2", :angle) == 45
  @test amount("45dgr", :angle) == "Julia doesn't know `dgr`"
  @test startswith(amount("2mm +", :length), "ParseError")

  # One amount goes in as tscircuit writes it; other code goes in a comment after its number
  @test attr_for("45°", :angle, 45) == "\"45deg\""
  @test attr_for("45deg", :angle, 45) == attr_for("45degrees", :angle, 45) == "\"45deg\""
  @test attr_for("0.5rad", :angle, amount("0.5rad", :angle)) == "\"0.5rad\""
  @test attr_for("-4mm", :length, -4) == "\"-4mm\""
  @test attr_for("2inch", :length, 50.8) == "\"2in\""
  @test attr_for("12", :length, 12) == "{12}"
  @test attr_for("1cm + 2mm", :length, 12) == "{12 /* 1cm + 2mm = 12 */}"
  @test attr_for("360° + 30", :angle, 390) == "{30 /* 360° + 30 = 30 */}"
  @test attr_for("45°", :length, 45) == "{45 /* 45° = 45 */}"   # a unit of the wrong kind is no amount for tscircuit
  @test attr_for("x > 1 ? 2mm : 3mm", :length, 3) == "{3}"  # a comment can't hold it in a tag

  # A field shows what the file has, so an edit shows before tscircuit builds the circuit again
  @test code_from_attr("\"45deg\"", :angle) == "45°"
  @test code_from_attr("\"2in\"", :length) == "2inch"
  @test code_from_attr("{12 /* 1cm + 2mm = 12 */}", :length, "mm") == "1cm + 2mm"
  @test code_from_attr("{30 /* 360° + 30 = 30 */}", :angle, "°") == "360° + 30"
  @test code_from_attr("{14 /* 1cm + 2mm = 12 */}", :length, "mm") == "14mm"   # the number was changed by hand
  @test code_from_attr("{5 /* the left edge */}", :length, "mm") == "5mm"
  @test code_from_attr("{57.3}", :angle, "°") == "57.3°"
  @test code_from_attr("{390}", :angle, "°") == "30°"
  @test code_from_attr("{-width / 2 + 4}", :length, "mm") === nothing   # only tscircuit works that out
  @test code_from_attr("\"45deg\"", :length, "mm") === nothing
  @test code_from_attr(nothing, :length) === nothing

  # Only the attribute of the field changes
  r1 = ComponentInfo(name="R1", ftype="simple_resistor")
  src = rewrite_component_attr(TEST_SRC, r1, "pcbX", "{12 /* 1cm + 2mm = 12 */}")
  @test component_attr_text(src, r1, "pcbX") == "{12 /* 1cm + 2mm = 12 */}"
  @test component_attr_text(src, r1, "pcbY") == component_attr_text(TEST_SRC, r1, "pcbY")
  src = rewrite_component_attr(src, r1, "pcbRotation", "\"45deg\"")
  @test component_attr_text(src, r1, "pcbRotation") == "\"45deg\""

  # A tag's place from the last build, after an edit made the tag longer, still finds the whole tag
  old = find_component_tag_span(TEST_SRC, "R1")
  stale = ComponentInfo(name="R1", ftype="simple_resistor", span_start=old[1], span_end=old[2])
  longer = rewrite_component_attr(TEST_SRC, stale, "pcbX", "{12 /* 1cm + 2mm = 12 */}")
  @test component_attr_text(longer, stale, "pcbX") == "{12 /* 1cm + 2mm = 12 */}"
  @test component_attr_text(longer, stale, "pcbY") == "{2}"
  shorter = rewrite_component_attr(longer, stale, "pcbX", "{1}")
  @test shorter == replace(TEST_SRC, "pcbX={-5}" => "pcbX={1}")
end
