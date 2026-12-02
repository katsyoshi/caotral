require "caotral/binary/elf"

module Caotral
  class Assembler
    class Reader
      SECTION_MATCHER = /\A\s*\.section\s+\.(?<context>.+)\s*\z/
      LABEL_MATCHER = /\A\s*(?<label>[_A-Za-z.]\w*):\s*\z/
      attr_reader :instructions
      def initialize(input:, debug: false)
        @input, @debug = input, debug
        @context = :text
        @instructions = Hash.new do |sections, section|
          sections[section] = Hash.new { |h, k| h[k] = Array.new }
        end
      end

      def read
        File.open(@input, "r") do |reader|
          current_label = nil
          reader.each_line do |line|
            if match = SECTION_MATCHER.match(line)
              @context = match[:context].to_sym
              current_label = nil
              next
            end
            if match = LABEL_MATCHER.match(line)
              label = match[:label]
              current_label = label
              next
            end
            next if current_label.nil?
                        
            @instructions[@context][current_label] << line
         end
        end
        @instructions
      end
    end
  end
end
