@use Unicode
@use "./model" BoardInfo ComponentInfo

"Convert a title or component name into a valid lowercase Julia identifier."
slugify_name(s::AbstractString; fallback::AbstractString="circuit") = begin
  raw = lowercase(Unicode.normalize(String(s); stripmark=true))
  out = replace(raw, r"[^a-z0-9]+" => "_")
  out = strip(out, '_')
  isempty(out) && return String(fallback)
  isdigit(first(out)) && (out = "c_" * out)
  String(out)
end

"Snap a millimetre coordinate to 0.5mm (or 0.1mm when `fine=true`)."
snap_coord(v::Real; fine::Bool=false) = begin
  step = fine ? 0.1 : 0.5
  r = round(Float64(v) / step, RoundNearestTiesAway) * step
  abs(r) < 1e-9 ? 0.0 : round(r; digits=2)
end

"Format a number concisely without trailing `.0`."
format_num(x::Real; digits::Int=2) = begin
  r = round(Float64(x); digits=digits)
  abs(r) < 1e-9 && (r = 0.0)
  isinteger(r) ? string(round(Int, r)) : string(r)
end

valid_utf8_span(src::String, start0::Int, end0::Int) = begin
  n = ncodeunits(src)
  0 <= start0 < end0 <= n || return false
  isvalid(src, start0 + 1) && (end0 == n || isvalid(src, end0 + 1))
end

splice_bytes(src::String, start0::Int, end0::Int, replacement::AbstractString) = begin
  valid_utf8_span(src, start0, end0) || return nothing
  bytes = codeunits(src)
  String(vcat(Vector{UInt8}(bytes[1:start0]), Vector{UInt8}(codeunits(String(replacement))), Vector{UInt8}(bytes[end0+1:end])))
end

"Locate the byte span `(start0, end0)` of a JSX tag `<tag ... name=\"comp_name\" ...>` in `source`."
find_component_tag_span(source::AbstractString, comp_name::AbstractString) = begin
  src = String(source)
  isempty(comp_name) && return nothing
  re = r"<([A-Za-z][A-Za-z0-9_-]*)\b([^<>]*?)/?>"
  for m in eachmatch(re, src)
    attrs = m.captures[2]
    nm = match(r"\bname\s*=\s*(?:\"([^\"]+)\"|'([^']+)')", attrs)
    nm === nothing && continue
    found = nm.captures[1] === nothing ? nm.captures[2] : nm.captures[1]
    if found == comp_name
      start0 = m.offset - 1
      end0 = start0 + ncodeunits(m.match)
      return (start0, end0)
    end
  end
  nothing
end

"Locate the byte span `(start0, end0)` of the first `<board ...>` opening tag in `source`."
find_board_tag_span(source::AbstractString) = begin
  src = String(source)
  m = match(r"<board\b([^<>]*?)>", src)
  m === nothing && return nothing
  start0 = m.offset - 1
  (start0, start0 + ncodeunits(m.match))
end

# A tag's place from the last build is right only while it holds one whole tag: an edit since then can make the tag
# longer or shorter, and the place would cut it short or run on past it
"""
The place of the tag of `comp` in `src`: where the last build found it, while
that's still one whole tag with its name, or else where its name is now
"""
resolve_component_span(src::String, comp::ComponentInfo) = begin
  if valid_utf8_span(src, comp.span_start, comp.span_end)
    tag = String(codeunits(src)[comp.span_start+1:comp.span_end])
    m = match(r"^<[A-Za-z][A-Za-z0-9_-]*\b[^<>]*?/?>$", tag)
    if m !== nothing
      nm = match(r"\bname\s*=\s*(?:\"([^\"]+)\"|'([^']+)')", tag)
      nm !== nothing && something(nm.captures[1], nm.captures[2]) == comp.name && return (comp.span_start, comp.span_end)
    end
  end
  find_component_tag_span(src, comp.name)
end

"The place of the `<board>` tag in `src`: where the last build found it, while that's still one whole tag, or else the first one"
resolve_board_span(src::String, board::BoardInfo) = begin
  if valid_utf8_span(src, board.span_start, board.span_end)
    tag = String(codeunits(src)[board.span_start+1:board.span_end])
    occursin(r"^<board\b[^<>]*?>$", tag) && return (board.span_start, board.span_end)
  end
  find_board_tag_span(src)
end

"The pattern of the attribute `attr` in a tag: `attr={...}`, `attr=\"...\"` or `attr='...'`, its value captured"
attr_pattern(attr::AbstractString) =
  Regex("(?<![A-Za-z0-9_-])" * attr * "\\s*=\\s*(\\{[^{}]*\\}|\"[^\"]*\"|'[^']*')")

"The text of the value of the attribute `attr` in the tag `tag_text`, with its braces or quotes, or nothing"
tag_attr_text(tag_text::AbstractString, attr::AbstractString) = begin
  m = match(attr_pattern(attr), String(tag_text))
  m === nothing ? nothing : String(m.captures[1])
end

"""
Replace or insert a JSX attribute `attr` inside a single tag slice `tag_text`.
With `raw=true`, `value_expr` is the attribute's value as the file has it, with
its braces or quotes.
"""
set_tag_attr(tag_text::AbstractString, attr::AbstractString, value_expr::AbstractString; quote_str::Bool=false, raw::Bool=false) = begin
  t = String(tag_text)
  formatted = raw ? String(value_expr) : quote_str ? "\"$(escape_string(String(value_expr)))\"" : "{$(value_expr)}"
  m = match(attr_pattern(attr), t)
  if m !== nothing
    old = m.match
    # Preserve string format with mm suffix when updating a dimension like width="30mm"
    if !raw && !quote_str && (occursin(r"\"[+-]?\d+(?:\.\d+)?mm\"$", old) || occursin(r"'[+-]?\d+(?:\.\d+)?mm'$", old))
      q = last(old)
      formatted = "$(q)$(value_expr)mm$(q)"
    end
    start0 = m.offset - 1
    end0 = start0 + ncodeunits(old)
    return splice_bytes(t, start0, end0, "$(attr)=$(formatted)")
  end
  # Insert before closing `/>` or `>`
  close_m = match(r"\s*/?>$", t)
  close_m === nothing && return nothing
  pos = close_m.offset - 1
  closing = close_m.match
  prefix = String(codeunits(t)[1:pos])
  sep = endswith(prefix, " ") || endswith(prefix, "\n") || endswith(prefix, "\t") ? "" : " "
  prefix * sep * "$(attr)=$(formatted)" * closing
end

"Surgically update one or more attributes on a component tag in `source`."
rewrite_component_attrs(source::AbstractString, comp::ComponentInfo, updates::Vector{Tuple{String,String,Bool}}) = begin
  src = String(source)
  span = resolve_component_span(src, comp)
  span === nothing && return nothing
  tag = String(codeunits(src)[span[1]+1:span[2]])
  for (attr, val, is_str) in updates
    next_tag = set_tag_attr(tag, attr, val; quote_str=is_str)
    next_tag === nothing && return nothing
    tag = next_tag
  end
  splice_bytes(src, span[1], span[2], tag)
end

"The text of the attribute `attr` on the tag of `comp` in `source`, with its braces or quotes, or nothing"
component_attr_text(source::AbstractString, comp::ComponentInfo, attr::AbstractString) = begin
  src = String(source)
  span = resolve_component_span(src, comp)
  span === nothing ? nothing : tag_attr_text(String(codeunits(src)[span[1]+1:span[2]]), attr)
end

"The text of the attribute `attr` on the `<board>` tag in `source`, with its braces or quotes, or nothing"
board_attr_text(source::AbstractString, board::BoardInfo, attr::AbstractString) = begin
  src = String(source)
  span = resolve_board_span(src, board)
  span === nothing ? nothing : tag_attr_text(String(codeunits(src)[span[1]+1:span[2]]), attr)
end

"Put `text`, an attribute's value with its braces or quotes, as `attr` on the tag of `comp` in `source`"
rewrite_component_attr(source::AbstractString, comp::ComponentInfo, attr::AbstractString, text::AbstractString) = begin
  src = String(source)
  span = resolve_component_span(src, comp)
  span === nothing && return nothing
  tag = set_tag_attr(String(codeunits(src)[span[1]+1:span[2]]), attr, text; raw=true)
  tag === nothing ? nothing : splice_bytes(src, span[1], span[2], tag)
end

"Put `text`, an attribute's value with its braces or quotes, as `attr` on the `<board>` tag in `source`"
rewrite_board_attr(source::AbstractString, board::BoardInfo, attr::AbstractString, text::AbstractString) = begin
  src = String(source)
  span = resolve_board_span(src, board)
  span === nothing && return nothing
  tag = set_tag_attr(String(codeunits(src)[span[1]+1:span[2]]), attr, text; raw=true)
  tag === nothing ? nothing : splice_bytes(src, span[1], span[2], tag)
end

"True when `comp` has a concrete JSX tag in `source` that can be moved surgically."
can_move_component(source::AbstractString, comp::ComponentInfo) =
  resolve_component_span(String(source), comp) !== nothing

"Surgically rewrite `pcbX` and `pcbY` on `comp` in `source`."
rewrite_component_pcb_pos(source::AbstractString, comp::ComponentInfo, x_mm::Real, y_mm::Real; fine::Bool=false) = begin
  sx = format_num(snap_coord(x_mm; fine=fine))
  sy = format_num(snap_coord(y_mm; fine=fine))
  rewrite_component_attrs(source, comp, [("pcbX", sx, false), ("pcbY", sy, false)])
end

"Surgically rewrite `schX` and `schY` on `comp` in `source`."
rewrite_component_sch_pos(source::AbstractString, comp::ComponentInfo, x::Real, y::Real; fine::Bool=false) = begin
  sx = format_num(snap_coord(x; fine=fine))
  sy = format_num(snap_coord(y; fine=fine))
  rewrite_component_attrs(source, comp, [("schX", sx, false), ("schY", sy, false)])
end

"Surgically rewrite `pcbRotation` on `comp` in `source`."
rewrite_component_rotation(source::AbstractString, comp::ComponentInfo, deg::Real) = begin
  d = mod(round(Float64(deg); digits=2), 360)
  rewrite_component_attrs(source, comp, [("pcbRotation", format_num(d), false)])
end

"The attribute that holds the primary electrical value of `comp`: `resistance`, `capacitance`, `inductance`, `color` or `value`"
value_attr(comp::ComponentInfo) = begin
  ft = lowercase(comp.ftype)
  occursin("resistor", ft) ? "resistance" :
  occursin("capacitor", ft) ? "capacitance" :
  occursin("inductor", ft) ? "inductance" :
  occursin("led", ft) ? "color" : "value"
end

"Surgically rewrite the primary electrical value prop on `comp` (`resistance`, `capacitance`, `inductance`, or `value`)."
rewrite_component_value(source::AbstractString, comp::ComponentInfo, val::AbstractString) =
  rewrite_component_attrs(source, comp, [(value_attr(comp), String(strip(val)), true)])

"Surgically rewrite `layer` (`top` or `bottom`) on `comp` in `source`."
rewrite_component_layer(source::AbstractString, comp::ComponentInfo, layer::AbstractString) = begin
  l = lowercase(strip(String(layer)))
  l in ("top", "bottom") || return nothing
  rewrite_component_attrs(source, comp, [("layer", l, true)])
end

"Surgically delete a component JSX tag (and its blank line indentation/newline) from `source`."
delete_component(source::AbstractString, comp::ComponentInfo) = begin
  src = String(source)
  span = resolve_component_span(src, comp)
  span === nothing && return nothing
  s0, e0 = span
  bytes = codeunits(src)
  n = length(bytes)
  while s0 > 0 && (bytes[s0] == UInt8(' ') || bytes[s0] == UInt8('\t'))
    s0 -= 1
  end
  if (s0 == 0 || bytes[s0] == UInt8('\n')) && e0 < n
    if bytes[e0 + 1] == UInt8('\r') && e0 + 1 < n && bytes[e0 + 2] == UInt8('\n')
      e0 += 2
    elseif bytes[e0 + 1] == UInt8('\n')
      e0 += 1
    end
  end
  splice_bytes(src, s0, e0, "")
end

"Surgically rewrite `width` and `height` on `<board>` in `source`."
rewrite_board_size(source::AbstractString, board::BoardInfo, width_mm::Real, height_mm::Real) = begin
  src = String(source)
  span = resolve_board_span(src, board)
  span === nothing && return nothing
  tag = String(codeunits(src)[span[1]+1:span[2]])
  w_str = format_num(max(5.0, snap_coord(width_mm; fine=true)))
  h_str = format_num(max(5.0, snap_coord(height_mm; fine=true)))
  tag = set_tag_attr(tag, "width", w_str; quote_str=false)
  tag === nothing && return nothing
  tag = set_tag_attr(tag, "height", h_str; quote_str=false)
  tag === nothing && return nothing
  splice_bytes(src, span[1], span[2], tag)
end

"Surgically update a destructured parameter default in `export default ({ name = old, ... }) => ...`."
rewrite_param_default(source::AbstractString, param_name::AbstractString, new_val; kind::Symbol=:auto) = begin
  src = String(source)
  m = match(r"export\s+default\s+(?:function(?:\s+[A-Za-z_$][A-Za-z0-9_$]*)?\s*)?\(\s*\{([\s\S]*?)\}", src)
  m === nothing && return nothing
  body = m.captures[1]
  body_start0 = m.offsets[1] - 1
  re = Regex("(?<![A-Za-z0-9_\$])" * param_name * "(\\s*=\\s*)([^,}\\n]+)")
  pm = match(re, body)
  pm === nothing && return nothing
  val_start0 = body_start0 + pm.offsets[2] - 1
  raw_old = pm.captures[2]
  trimmed_old = rstrip(raw_old)
  val_end0 = val_start0 + ncodeunits(trimmed_old)

  formatted = if kind === :boolean || new_val isa Bool
    Bool(new_val) ? "true" : "false"
  elseif kind === :number || (new_val isa Real && !(new_val isa Bool))
    format_num(new_val; digits=4)
  else
    s = String(new_val)
    q = startswith(strip(trimmed_old), "'") ? "'" : "\""
    "$(q)$(escape_string(s))$(q)"
  end
  splice_bytes(src, val_start0, val_end0, formatted)
end

"Starter parametric tscircuit board for new files and Markdown blocks."
starter_circuit(title::AbstractString="Blinky") = """
export default ({
  width = 36,
  height = 22,
  resistance = "470ohm",
}: {
  width?: number
  height?: number
  resistance?: string
}) => (
  <board width={width} height={height} title="$(escape_string(String(title)))">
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
"""

export slugify_name, snap_coord, format_num, find_component_tag_span, find_board_tag_span,
       can_move_component, rewrite_component_pcb_pos, rewrite_component_sch_pos,
       rewrite_component_rotation, rewrite_component_value, rewrite_component_layer,
       delete_component, rewrite_board_size, rewrite_param_default, starter_circuit,
       tag_attr_text, component_attr_text, board_attr_text, rewrite_component_attr, rewrite_board_attr, value_attr
