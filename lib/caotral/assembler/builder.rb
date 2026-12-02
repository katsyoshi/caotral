require "caotral/binary/elf"

require_relative "builder/text"

module Caotral
  class Assembler
    class Builder
      SHT = Caotral::Binary::ELF::SectionHeader::SHT
      SHF = Caotral::Binary::ELF::SectionHeader::SHF

      def initialize(instructions:) = @instructions = instructions

      def build
        elf = Caotral::Binary::ELF.new
        elf.header = Caotral::Binary::ELF::Header.new

        sections = []
        sections << [nil, nil]
        sections << [".text", assemble_text(@instructions[:text])]
        sections << [".rodata", assemble_rodata(@instructions[:rodata])]
        sections << [".strtab", Caotral::Binary::ELF::Section::Strtab.new]
        sections << [".symtab", Caotral::Binary::ELF::Section::Symtab.new]
        sections << [".shstrtab", Caotral::Binary::ELF::Section::Strtab.new]
        sections.each do |(section_name, body)|
          header = Caotral::Binary::ELF::SectionHeader.new
          section = Caotral::Binary::ELF::Section.new(header:, body:, section_name:)
          elf.sections << section
        end
        strtab = elf.find_by_name(".strtab")
        symtab = elf.find_by_name(".symtab")
        symtab.body = build_symtab(strtab.body)
        elf
      end

      private
      def assemble_text(instructions)
        text = Caotral::Assembler::Builder::Text.new(instructions:)
        instructions.each do |label, lines|
          text.entries << { label:, size: 0 }
          lines.each { |line| text.assemble!(line) }
        end
        text.build
      end

      def build_symtab(strtab)
        entries = []
        entries << Caotral::Binary::ELF::Section::Symtab.new.set!(name: 0, info: 0, shndx: 0, value: 0, size: 0)
        name = strtab.offset_of("main")
        entries << Caotral::Binary::ELF::Section::Symtab.new.set!(name:, info: 0x12, other: 0, shndx: 1, value: 0, size: 0)
        entries
      end

      def assemble_rodata(data)
        type = SHT[:progbits]
        flags = SHF[:ALLOC]
        rodata = Caotral::Binary::ELF::Section.new(
          header: Caotral::Binary::ELF::SectionHeader.new.set!(type:, flags:, addralign: 1),
          body: [],
          section_name: ".rodata"
        )
        rodata.body = data.map do |_label, lines|
          lines.map do |line|
            m = line.match(/\A\s*\.asciz\s+"(?<name>[^"]*)"\s*\z/)
            next unless m[:name]
            m[:name]
          end.compact
        end.flatten.join("\0") + "\0"
        rodata
      end
    end
  end
end
