# The functions that the code of an agent calls on a TSCircuit board, and
# nothing else: see agent.jl.
#
# Ladder gives the agent's code these functions, and its sandbox counts this
# module as the code's own. So the code calls them without asking, and it can
# give them methods of its own. That's why this module has only their names.
# agent.jl gives each its method, and does each check with functions of its
# own module, which the agent's code can't change or call without asking.

function board end
function parts end
function nets end
function checks end
function parameters end
function selected end
function source end
function move! end
function rotate! end
function layer! end
function value! end
function remove! end
function set! end
function size! end
function see! end
function undo! end
function redo! end
function save! end
function reload! end
function reference end
