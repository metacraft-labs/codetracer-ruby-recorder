# frozen_string_literal: true

# Ruby port of motion_reference: one corner case of a debugger's stepping
# motions per phase, called from main in a fixed order, with the same phases,
# calls and marker ids as every other port.
require_relative 'motion_helper' # @m:import_helper

# C4: a leaf method with a one-line body.
def leaf(value) # @m:leaf_def
  value + 1 # @m:leaf_body
end # @m:leaf_return

# C2: a simple call.
def simple(value) # @m:simple_def
  doubled = value * 2 # @m:simple_body
  doubled # @m:simple_value
end # @m:simple_return

# C3: three frames deep.
# Note: middle_return and outer_return mark the post-call expression line
# where Step Out from inner/middle lands; inner_return (and leaf/simple/etc.)
# marks `end`, which is the last step Reverse Step Into enters.
def inner(value) # @m:inner_def
  value * 3 # @m:inner_body
end # @m:inner_return

def middle(value) # @m:middle_def
  tripled = inner(value) # @m:middle_call_inner
  tripled + 1 # @m:middle_return
end # @m:middle_end

def outer(value) # @m:outer_def
  result = middle(value) # @m:outer_call_middle
  result + 10 # @m:outer_return
end # @m:outer_end

# C5: sibling calls and a call whose arguments are calls.
def left(value) # @m:left_def
  value - 1 # @m:left_body
end # @m:left_return

def right(value) # @m:right_def
  value + 1 # @m:right_body
end # @m:right_return

def combine(left_value, right_value) # @m:combine_def
  left_value * right_value # @m:combine_body
end # @m:combine_return

# C6: direct and mutual recursion.
def fact(n) # @m:fact_def
  if n <= 1 # @m:fact_base_test
    return 1 # @m:fact_base_return
  end
  n * fact(n - 1) # @m:fact_recurse
end # @m:fact_end

def even?(n) # @m:even_def
  if n.zero? # @m:even_base_test
    return true # @m:even_base_return
  end
  odd?(n - 1) # @m:even_recurse
end # @m:even_end

def odd?(n) # @m:odd_def
  if n.zero? # @m:odd_base_test
    return false # @m:odd_base_return
  end
  even?(n - 1) # @m:odd_recurse
end # @m:odd_end

# C7: an early return and a branch that is never taken.
def classify(value) # @m:classify_def
  if value.negative? # @m:classify_negative_test
    return 'negative' # @m:classify_early_return
  end
  if value.zero? # @m:classify_zero_test
    return 'zero' # @m:classify_zero_return
  end
  'positive' # @m:classify_final_return
end # @m:classify_end

# C9: a helper that calls the block it is given.
def apply_twice(callback, value) # @m:apply_def
  once = callback.call(value) # @m:apply_first_call
  callback.call(once) # @m:apply_second_call
end # @m:apply_end

# C10: an exception raised two frames below the handler.
def deep_throw(value) # @m:deep_throw_def
  raise ArgumentError, value.to_s # @m:deep_throw_raise
end # @m:deep_throw_end

def mid_pass(value) # @m:mid_pass_def
  deep_throw(value) # @m:mid_pass_call
  value # @m:mid_pass_unreached
end # @m:mid_pass_end

def catch_site(value) # @m:catch_site_def
  begin # @m:catch_try
    mid_pass(value) # @m:catch_call
    'no error' # @m:catch_unreached
  rescue ArgumentError # @m:catch_except
    'caught' # @m:catch_handler
  end
end # @m:catch_site_end

def phase_straight_line # @m:phase_straight_def
  # C1: straight-line statements.
  a = 1 # @m:straight_a
  b = a + 2 # @m:straight_b
  c = a + b # @m:straight_c
  c # @m:straight_return
end

def phase_calls # @m:phase_calls_def
  # C2, C4: a simple call and a leaf call.
  before = 5 # @m:call_before
  s = simple(before) # @m:call_simple
  after = s + 1 # @m:after_simple
  lv = leaf(after) # @m:call_leaf
  lv # @m:after_leaf
end

def phase_nested # @m:phase_nested_def
  # C3: outer -> middle -> inner.
  n = outer(2) # @m:call_outer
  n # @m:after_outer
end

def phase_siblings # @m:phase_siblings_def
  # C5: left() and right() run before combine() on the same line.
  product = combine(left(4), right(4)) # @m:call_combine
  product # @m:after_combine
end

def phase_recursion # @m:phase_recursion_def
  # C6: fact(3) recurses twice; even?(3) alternates with odd?.
  f = fact(3) # @m:call_fact
  parity = even?(3) # @m:call_even
  [f, parity] # @m:after_recursion
end

def phase_branches # @m:phase_branches_def
  # C7: one early return, one fall-through.
  first = classify(-1) # @m:call_classify_negative
  second = classify(7) # @m:call_classify_positive
  [first, second] # @m:after_classify
end

def phase_loops # @m:phase_loops_def
  # C8: next (continue), break, a nested loop and a loop that never runs.
  # `while` keeps every body in this method's frame, as the other ports'
  # loops do; an `each` block would run its body in a block frame of its own.
  total = 0 # @m:loop_init
  i = -1 # @m:loop_counter_init
  while (i += 1) < 5 # @m:loop_head
    if i == 1 # @m:loop_continue_test
      next # @m:loop_continue
    end
    if i == 3 # @m:loop_break_test
      break # @m:loop_break
    end
    total += i # @m:loop_body
  end
  row = 0 # @m:nested_outer_init
  while row < 2 # @m:nested_outer_head
    col = 0 # @m:nested_inner_init
    while col < 2 # @m:nested_inner_head
      total += row * col # @m:nested_body
      col += 1 # @m:nested_inner_step
    end
    row += 1 # @m:nested_outer_step
  end
  while false # @m:zero_loop_head
    total += 100 # @m:zero_loop_body
  end
  total # @m:after_loops
end

def phase_closures # @m:phase_closures_def
  # C9: a lambda passed to a helper that calls it twice.
  offset = 3 # @m:closure_capture
  add = ->(v) { v + offset } # @m:closure_body
  result = apply_twice(add, 1) # @m:call_apply
  result # @m:after_apply
end

def phase_exceptions # @m:phase_exceptions_def
  # C10: the exception unwinds deep_throw and mid_pass into catch_site.
  outcome = catch_site(9) # @m:call_catch_site
  outcome # @m:after_catch_site
end

def phase_multi_file # @m:phase_multi_file_def
  # C11: a call into another file.
  scaled = helper_scale(6) # @m:call_helper
  scaled # @m:after_helper
end

def phase_same_line # @m:phase_same_line_def
  # C12: three statements on one line.
  x = 1; y = x + 1; z = x + y # @m:same_line
  z # @m:after_same_line
end

def main # @m:main_def
  phase_straight_line # @m:main_straight
  phase_calls # @m:main_calls
  phase_nested # @m:main_nested
  phase_siblings # @m:main_siblings
  phase_recursion # @m:main_recursion
  phase_branches # @m:main_branches
  phase_loops # @m:main_loops
  phase_closures # @m:main_closures
  phase_exceptions # @m:main_exceptions
  phase_multi_file # @m:main_multi_file
  phase_same_line # @m:main_same_line
  puts 'done' # @m:main_last
end

main # @m:program_entry
