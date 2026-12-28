# frozen_string_literal: true

# Loads the shared keep/ignore table used by the Ruby and native tests.
module IgnorePathCases
  PATH = File.expand_path('ignore_path_cases.txt', __dir__)

  module_function

  def load(path = PATH)
    roots = []
    keep = []
    cases = []
    section = nil
    File.readlines(path, chomp: true).each do |line|
      stripped = line.strip
      next if stripped.empty? || stripped.start_with?('#')

      case stripped
      when 'roots:'
        section = :roots
      when 'keep:'
        section = :keep
      when 'cases:'
        section = :cases
      else
        case section
        when :roots
          roots << stripped
        when :keep
          keep << stripped
        when :cases
          decision, case_path = stripped.split(/\s+/, 2)
          raise "bad case line: #{line}" unless %w[ignore keep].include?(decision) && case_path

          cases << { path: case_path, ignore: decision == 'ignore' }
        else
          raise "line outside a section: #{line}"
        end
      end
    end
    { roots: roots, keep: keep, cases: cases }
  end
end
