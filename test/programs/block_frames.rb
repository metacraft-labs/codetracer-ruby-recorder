# frozen_string_literal: true

# Every way a Ruby block, proc or lambda is entered, for
# test/test_block_call_frames.rb. The line a block opens on carries a
# `# block:<name>` marker; the test reads each block's expected entry line
# from these markers, so editing this file cannot leave it checking stale
# line numbers.

# A helper that calls the callable it is given, twice.
def apply_twice(callback, value)
  once = callback.call(value)
  callback.call(once)
end

# A helper that yields to its block.
def with_yield(value)
  yield(value)
end

# An endless method: MRI fires the block's `b_call` directly after this
# method's `call`, with no line event in between.
def yield_now(value) = yield(value)

# A method defined by a block. MRI reports its body both as a method call and
# as a block call; it is one frame, not two.
class Greeter
  define_method(:greet) do |name| # bmethod:greet
    "hello #{name}"
  end
end

def run_blocks
  offset = 3
  add = ->(v) { v + offset } # block:lambda
  twice = apply_twice(add, 1)
  scale = proc { |v| v * 2 } # block:proc
  doubled = scale.call(twice)
  yielded = with_yield(doubled) { |v| v - 1 } # block:yield
  sum = 0
  [1, 2].each do |v| # block:each
    sum += v
  end
  now = yield_now(sum) { |v| v + 1 } # block:endless
  Greeter.new.greet(now)
  yielded + sum + now
end

result = run_blocks
top = [result].map { |v| v + 1 } # block:main
puts top.first
