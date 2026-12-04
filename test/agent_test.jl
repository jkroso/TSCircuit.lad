# Tests of what a TSCircuit board offers the agent beside it in Ladder: agent.jl.
# Run with:
#   KIP_FROZEN=1 julia -O0 --threads=2,1 --project=/Users/jake/Desktop/JuliaLang/Ladder /Users/jake/Desktop/JuliaLang/TSCircuit.lad/test/agent_test.jl
#
# The agent's code runs as an agent's would, through Ladder's Repl and its
# sandbox, which says no to each step that it would ask the user about.

@use Test: @test, @testset
@use "github.com/jkroso/URI.jl/FS" => FS
@use "/Users/jake/Desktop/JuliaLang/Ladder/main" => K
@use "/Users/jake/Desktop/JuliaLang/Ladder/agent/repl" => Repls
@use "/Users/jake/Desktop/JuliaLang/Ladder/agent/for_agents" => Offer
@use "../main" => TSCircuit
@use "../circuit_view" set_source!

const dir = realpath(mktempdir())

wait_for(pred; timeout=25.0, tick=() -> nothing) = begin
  deadline = time() + timeout
  while time() < deadline
    tick()
    pred() && return true
    sleep(0.02)
  end
  pred()
end

"Run `code` as the agent would, and give what it says, failing the test when the code fails"
said(r, code) = ((text, failed) = Repls.run_code(r, code); failed && @warn "The agent's code failed" code text; @test !failed; text)
"Run `code` as the agent would, and give what it says when it fails, failing the test when it doesn't"
refused(r, code) = ((text, failed) = Repls.run_code(r, code); @test failed; text)

TSCircuit.start(K)

try
  @testset "a board in its own file says what it is, and its functions read and change it" begin
    path = joinpath(dir, "blinky.circuit.tsx")
    write(path, TSCircuit.starter_circuit("Blinky"))
    e = K.build_editor(path)
    o = FS.File(path)
    v = K.page_view(e, o)
    @test v isa TSCircuit.CircuitView
    @test wait_for(() -> v.result !== nothing && v.result.ok; tick=() -> K.EACH_FRAME[:tscircuit](e))
    @test K.agent_shown(e) === v

    # What Ladder tells the agent
    @test occursin("TSCircuit board", Offer.about(v))
    @test occursin("reference(shown)", Offer.guide(v)) && occursin("- `move!(shown, name, x, y; schematic=false)`", Offer.guide(v))
    st = Offer.status(v)
    @test occursin("\"Blinky\"", st) && occursin("blinky.circuit.tsx", st) && occursin("4 parts, 5 traces", st)
    @test length(Offer.tools(v)) == 20

    asked = String[]
    r = Repls.Repl("Test", dir; shown=() -> v, ask=(action, code) -> (push!(asked, action.words); false))

    # Reading
    @test said(r, "length(parts(shown))") == "4"
    @test said(r, "p = first(filter(p -> p.name == \"R1\", parts(shown))); (p.x, p.y, p.editable)") == "(-6.0, 0.0, true)"
    @test said(r, "board(shown).width") == "36.0"
    @test said(r, "join((p.name for p in parameters(shown)), \",\")") == "width,height,resistance"
    @test said(r, "checks(shown) isa Vector") == "true"
    @test said(r, "selected(shown)") == "It ran, and came to nothing."
    @test said(r, "occursin(\"<led\", source(shown))") == "true"

    # Changing: each change goes in the code in the window, compiles, and says so
    @test occursin("compiled", said(r, "move!(shown, \"R1\", 3, -2.5)"))
    @test occursin("pcbX={3}", v.source) && occursin("pcbY={-2.5}", v.source)
    @test said(r, "p = first(filter(p -> p.name == \"R1\", parts(shown))); (p.x, p.y)") == "(3.0, -2.5)"
    said(r, "move!(shown, \"R1\", -2, 1; schematic=true)")
    @test occursin("schX={-2}", v.source) && occursin("schY={1}", v.source)
    said(r, "rotate!(shown, \"D1\", 450)")
    @test occursin("pcbRotation={90}", v.source)
    said(r, "value!(shown, \"C1\", \"4.7uF\")")
    @test occursin("capacitance=\"4.7uF\"", v.source)
    said(r, "layer!(shown, \"C1\", \"bottom\")")
    @test occursin("layer=\"bottom\"", v.source)
    said(r, "set!(shown, \"width\", 40)")
    @test occursin("width = 40,", v.source) && v.result.board.width ≈ 40.0
    said(r, "set!(shown, \"resistance\", \"1k\")")
    @test occursin("resistance = \"1k\",", v.source)
    # A side that's a parameter changes as the parameter
    said(r, "size!(shown, 44, 30)")
    @test occursin("width = 44,", v.source) && occursin("height = 30,", v.source)
    @test v.result.board.width ≈ 44.0 && v.result.board.height ≈ 30.0
    said(r, "remove!(shown, \"C1\")")
    @test !occursin("name=\"C1\"", v.source) && length(v.result.components) == 3

    # ⌘Z's steps
    said(r, "undo!(shown)")
    @test occursin("name=\"C1\"", v.source)
    said(r, "redo!(shown)")
    @test !occursin("name=\"C1\"", v.source)
    said(r, "see!(shown, \"schematic\")")
    @test v.mode === :schematic

    # What isn't a number or plain text never reaches the code
    before = v.source
    @test occursin("plain text", refused(r, "value!(shown, \"R1\", \"1k\\\" onClick={() => 1}\")"))
    @test occursin("must be a number", refused(r, "move!(shown, \"R1\", \"1} x={2\", 0)"))
    @test occursin("finite", refused(r, "rotate!(shown, \"R1\", NaN)"))
    @test occursin("takes a number", refused(r, "set!(shown, \"width\", \"40\")"))
    @test occursin("no part called R9", refused(r, "move!(shown, \"R9\", 0, 0)"))
    @test occursin("no parameter called depth", refused(r, "set!(shown, \"depth\", 3)"))
    @test v.source == before

    # tscircuit's skill
    @test startswith(said(r, "reference(shown)"), "[In Ladder:")
    @test occursin("<trace", said(r, "reference(shown, \"trace\")"))
    @test said(r, "reference(shown, \"<trace />\") == reference(shown, \"./elements/trace.md\")") == "true"
    @test occursin("syntax primer", said(r, "reference(shown, \"SYNTAX\")"))
    @test occursin("<board", said(r, "reference(shown, \"minimal-board\")"))
    @test occursin("no part called", refused(r, "reference(shown, \"../../agent.jl\")"))

    # Saving, and reading the file again after it changed
    @test occursin("aren't saved", refused(r, "reload!(shown)"))
    said(r, "save!(shown)")
    @test read(path, String) == v.source
    write(path, replace(v.source, "width = 44," => "width = 60,"))
    said(r, "reload!(shown)")
    @test v.result.board.width ≈ 60.0

    # The functions' own module is the agent's, but the module that checks is not
    @test isempty(asked)
    refused(r, "methods(move!).ms[1].module.edit!(shown, \"export default () => null\")")
    @test !isempty(asked) && v.source != "export default () => null"
    # A method that the agent gives a function is its own code, which the sandbox checks
    @test said(r, "M = parentmodule(move!); M.move!(v::Int) = v + 1; move!(1)") == "2"
    Repls.close!(r)
  end

  @testset "a board in a page offers itself while the caret is in it, and its page's sums change in the page" begin
    path = joinpath(dir, "bar.md")
    write(path, """
    # LED Bar

    ```sheet
    leds = 3
    ```

    ```tscircuit
    export default ({ width = 40, leds = 1 }: { width?: number; leds?: number }) => (
      <board width={width} height={20} title="LED Bar">
        {Array.from({ length: leds }, (_, i) => (
          <resistor key={i} name={`R\${i + 1}`} resistance="470ohm" footprint="0402" pcbX={-12 + i * 8} />
        ))}
        <led name="D1" color="green" footprint="0603" pcbY={5} />
      </board>
    )
    ```
    """)
    e = K.build_editor(path)
    fence = findfirst(l -> strip(l) == "```tscircuit", e.buf.lines)
    close = findnext(l -> strip(l) == "```", e.buf.lines, fence + 1)
    v = K.block_make(TSCircuit.CircuitView, 1)
    v.first, v.last = fence, close
    setfield!(v, :parent, e)
    e.nodes[(:block, "tscircuit", path, 1)] = v
    push!(get!(e.nodes, :block_registry, Any[]), ("tscircuit", path, v))
    K.reread!(v, e.buf.lines[fence+1:close-1])
    @test wait_for(() -> v.result !== nothing && v.result.ok; tick=() -> K.block_tick!(v))
    @test v.page_props["leds"] == 3

    e.buf.caret = (fence + 2, 0)
    @test K.agent_shown(e) === v
    @test occursin("a tscircuit block of the page", Offer.status(v))

    r = Repls.Repl("Test", dir; shown=() -> v, ask=(action, code) -> false)
    @test said(r, "only(filter(p -> p.name == \"leds\", parameters(shown))).from_page") == "3"
    # A part that code makes in a loop has no tag of its own
    @test occursin("no tag of its own", refused(r, "move!(shown, \"R2\", 0, 0)"))
    said(r, "move!(shown, \"D1\", 2, 6)")
    @test occursin("pcbX={2}", v.source)
    said(r, "set!(shown, \"leds\", 2)")
    @test v.page_props["leds"] == 2 && any(l -> occursin(r"^leds\s*=\s*2\s*$", l), e.buf.lines)
    @test count(c -> startswith(c.name, "R"), v.result.components) == 2
    @test occursin("no file of its own", refused(r, "reload!(shown)"))
    Repls.close!(r)
  end
finally
  TSCircuit.stop_worker!()
  rm(dir; recursive=true, force=true)
end
