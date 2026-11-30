require "set"
require "caotral/binary/elf"

module Caotral
  class Linker
    class Builder
      include Caotral::Binary::ELF::Utils
      NULL_BIN = "\x00".b.freeze
      NOP_BIN = "\x90".b.freeze
      REL_TYPES = Caotral::Binary::ELF::Section::Rel::TYPES
      DYNAMIC_TAGS = Caotral::Binary::ELF::Section::Dynamic::TAG_TYPES
      SYMTAB_BIND = { locals: 0, globals: 1, weaks: 2, }.freeze
      BIND_BY_VALUE = SYMTAB_BIND.invert.freeze
      RELOCATION_SECTION_NAMES = [".rela.text", ".rel.text", ".rela.data", ".rel.data"].freeze
      ALLOW_RELOCATION_TYPES = [REL_TYPES[:AMD64_PC32], REL_TYPES[:AMD64_PLT32],].freeze
      GOT_RELOCATION_TYPES = [REL_TYPES[:AMD64_REX_GOTPCRELX], REL_TYPES[:AMD64_GOTPCREL],].freeze
      GENERATED_SECTION_NAMES = [".text", ".data", ".strtab", ".symtab", ".shstrtab", /\.rela?\./, ".dynstr", ".dynsym", ".dynamic", ".interp", ".rela.dyn", ".plt", ".got.plt"].freeze
      SHT = Caotral::Binary::ELF::SectionHeader::SHT
      SHF = Caotral::Binary::ELF::SectionHeader::SHF
      SectionDynamic = Caotral::Binary::ELF::Section::Dynamic
      SymbolTableMethods = Caotral::Binary::ELF::SymbolTable
      UNSUPPORTED_REL_TYPES = [REL_TYPES[:AMD64_GOTPCRELX],].freeze
      REJECT_DYNAMIC_TAGS = [
        DYNAMIC_TAGS[:PLTRELSZ],
        DYNAMIC_TAGS[:PLTREL],
        DYNAMIC_TAGS[:JMPREL],
      ].freeze

      attr_reader :symbols, :linker_metadata

      def initialize(elf_objs:, executable: true, debug: false, shared: false, pie: false, needed: [], archives: [])
        @elf_objs = elf_objs
        @archives = archives.map { |archive| Caotral::Binary::Archive::Reader.new(archive).read! }
        @executable, @debug, @shared, @pie, @needed = executable, debug, shared, pie, needed
        @symbols = {
          locals: Set.new,
          globals: { undefined: Set.new, defined: Hash.new }.freeze,
          weaks: Set.new,
        }.freeze
        @linker_metadata = {}
      end

      def build
        raise Caotral::Binary::ELF::Error, "no ELF objects to link" if @elf_objs.empty?
        elf = Caotral::Binary::ELF.new
        elf_obj = @elf_objs.first
        null_section = Caotral::Binary::ELF::Section.new(
          body: nil,
          section_name: "",
          header: Caotral::Binary::ELF::SectionHeader.new
        )
        text_section = Caotral::Binary::ELF::Section.new(
          body: String.new,
          section_name: ".text",
          header: Caotral::Binary::ELF::SectionHeader.new
        )
        rodata_section = Caotral::Binary::ELF::Section.new(
          body: String.new,
          section_name: ".rodata",
          header: Caotral::Binary::ELF::SectionHeader.new
                    .set!(type: SHT[:progbits], flags: SHF[:ALLOC], addralign: 16)
        )
        data_section = Caotral::Binary::ELF::Section.new(
          body: String.new,
          section_name: ".data",
          header: Caotral::Binary::ELF::SectionHeader.new
                    .set!(type: SHT[:progbits], flags: SHF[:ALLOC] | SHF[:WRITE], addralign: 8)
        )
        plt_section = Caotral::Binary::ELF::Section.new(
          body: [[0xff, 0x35, 0, 0, 0, 0, 0xff, 0x25, 0, 0, 0, 0, 0x0f, 0x1f, 0x40, 0]],
          section_name: ".plt",
          header: Caotral::Binary::ELF::SectionHeader.new
                    .set!(type: SHT[:progbits], flags: SHF[:ALLOC] | SHF[:EXECINSTR], addralign: 16)
        )
        got_section = Caotral::Binary::ELF::Section.new(
          body: [],
          section_name: ".got",
          header: Caotral::Binary::ELF::SectionHeader.new
                    .set!(type: SHT[:progbits], flags: SHF[:ALLOC] | SHF[:WRITE], addralign: 8)
        )
        got_plt_section = Caotral::Binary::ELF::Section.new(
          body: [[0] * 8, [0] * 8, [0] * 8],
          section_name: ".got.plt",
          header: Caotral::Binary::ELF::SectionHeader.new
                    .set!(type: SHT[:progbits], flags: SHF[:ALLOC] | SHF[:WRITE], addralign: 8)
        )
        rela_plt_section = Caotral::Binary::ELF::Section.new(
          body: [],
          section_name: ".rela.plt",
          header: Caotral::Binary::ELF::SectionHeader.new
                    .set!(type: SHT[:rela], flags: SHF[:ALLOC], addralign: 8, entsize: 24)
        )
        strtab_section = Caotral::Binary::ELF::Section.new(
          body: Caotral::Binary::ELF::Section::Strtab.new("\0".b),
          section_name: ".strtab",
          header: Caotral::Binary::ELF::SectionHeader.new
        )
        bss_section = Caotral::Binary::ELF::Section.new(
          body: nil,
          section_name: ".bss",
          header: Caotral::Binary::ELF::SectionHeader.new
                    .set!(type: SHT[:nobits], flags: SHF[:ALLOC] | SHF[:WRITE], addralign: 8)
        )
        symtab_section = Caotral::Binary::ELF::Section.new(
          body: [],
          section_name: ".symtab",
          header: Caotral::Binary::ELF::SectionHeader.new
        )
        symtab_section.extend(SymbolTableMethods)
        shstrtab_section = Caotral::Binary::ELF::Section.new(
          body: Caotral::Binary::ELF::Section::Strtab.new("\0".b),
          section_name: ".shstrtab",
          header: Caotral::Binary::ELF::SectionHeader.new
        )
        rela_dyn_section = Caotral::Binary::ELF::Section.new(
          body: [],
          section_name: ".rela.dyn",
          header: Caotral::Binary::ELF::SectionHeader.new
                    .set!(flags: SHF[:ALLOC], info: 0, addralign: 8)
        )

        start_bytes = [0xe8, *[0] * 4, 0x48, 0x89, 0xc7, 0x48, 0xc7, 0xc0, 0x3c, 0x00, 0x00, 0x00, 0x0f, 0x05]
        exec_text_offset = 0x1000
        base_addr = 0x400000
        base_addr = 0 if @pie
        unless @executable
          start_bytes = []
          base_addr = 0
        end
        vaddr = base_addr + exec_text_offset
        start_len = start_bytes.length
        sections = []
        rel_sections = []
        rel_texts = []
        pending_relative_relocations = []
        pending_got_relocations = []
        dynamic_symbol_pairs = []
        elf.header = elf_obj.header.dup
        strtab_names = []
        text_offsets = {}
        rodata_offsets = {}
        bss_offsets = {}
        data_offsets = {}
        got_offsets = {}
        got_plt_offsets = {}
        text_offset = 0
        rodata_offset = 0
        data_offset = 0
        bss_offset = 0
        got_plt_offset = 24
        bss_present = false
        text_addralign = 1
        rodata_addralign = 1
        data_addralign = 1
        bss_addralign = 1
        sym_by_elf = Hash.new { |h, k| h[k] = [] }
        dynstr, dynsym = build_shared_dynamic_sections if dynamic?

        start_len = 0 if @executable && @elf_objs.any? { |elf| elf.entry_start? }

        @elf_objs.each do |elf_obj|
          text = elf_obj.find_by_name(".text")
          unless text.nil?
            alignment = [text.header.addralign, 1].max
            aligned_offset = align_up(start_len + text_offset, alignment) - start_len
            padding_size = aligned_offset - text_offset

            text_section.body << (NOP_BIN * padding_size)
            text_offsets[elf_obj.object_id] = aligned_offset
            text_section.body << text.body
            text_offset = aligned_offset + text.build.bytesize
            text_addralign = [text_addralign, alignment].max
          end
          rodata = elf_obj.find_by_name(".rodata")
          unless rodata.nil?
            alignment = [rodata.header.addralign, 1].max
            aligned_offset = align_up(rodata_offset, alignment)
            padding_size = aligned_offset - rodata_offset

            rodata_section.body << (NULL_BIN * padding_size)
            rodata_offsets[elf_obj.object_id] = aligned_offset
            rodata_section.body << rodata.body
            rodata_offset = aligned_offset + rodata.build.bytesize
            rodata_addralign = [rodata_addralign, alignment].max
          end
          data = elf_obj.find_by_name(".data")
          unless data.nil?
            alignment = [data.header.addralign, 1].max
            aligned_offset = align_up(data_offset, alignment)
            padding_size = aligned_offset - data_offset

            data_section.body << (NULL_BIN * padding_size)
            data_offsets[elf_obj.object_id] = aligned_offset
            data_section.body << data.body
            data_offset = aligned_offset + data.build.bytesize
            data_addralign = [data_addralign, alignment].max
          end
          bss = elf_obj.find_by_name(".bss")
          unless bss.nil?
            bss_present = true
            alignment = [bss.header.addralign, 1].max
            bss_offset = align_up(bss_offset, alignment)
            bss_addralign = [bss_addralign, alignment].compact.max
            bss_offsets[elf_obj.object_id] = bss_offset
            bss_offset += bss.memory_size
          end
          strtab = elf_obj.find_by_name(".strtab")
          strtab.body.names.split("\0").each { |name| strtab_names << name } unless strtab.nil?
          symtab = elf_obj.find_by_name(".symtab")
          base_index = nil
          unless symtab.nil?
            base_index = symtab_section.body.size
            text_index = elf_obj.sections.index(text) unless text.nil?
            bss_index = elf_obj.sections.index(bss) unless bss.nil?
            data_index = elf_obj.sections.index(data) unless data.nil?
            rodata_index = elf_obj.sections.index(rodata) unless rodata.nil?

            symtab.body.each_with_index do |st, index|
              sym = Caotral::Binary::ELF::Section::Symtab.new
              name, info, other, shndx, value, size = st.build.unpack("L<CCS<Q<Q<")
              sym_by_elf[elf_obj] << sym
              value += text_offsets.fetch(elf_obj.object_id, 0) if shndx == text_index
              value += bss_offsets.fetch(elf_obj.object_id, 0) if shndx == bss_index
              value += data_offsets.fetch(elf_obj.object_id, 0) if shndx == data_index
              value += rodata_offsets.fetch(elf_obj.object_id, 0) if shndx == rodata_index
              sym.set!(name:, info:, other:, shndx:, value:, size:)
              sym.name_string = strtab.body.lookup(name) unless strtab.nil?
              symtab_section.body << sym
            end
          end
          rels = elf_obj.select_by_names(RELOCATION_SECTION_NAMES).map do |section|
            rel_section = Caotral::Binary::ELF::Section.new(
              body: [],
              section_name: section.section_name,
              header: Caotral::Binary::ELF::SectionHeader.new
            )
            section.body.each do |rel|
              sym = base_index.nil? ? rel.sym : base_index + rel.sym
              if rel.type == REL_TYPES[:AMD64_64]
                relocation = Caotral::Binary::ELF::Section::Rel.new.set!(
                  offset: 0,
                  info: (0 << 32) | REL_TYPES[:AMD64_RELATIVE],
                  addend: 0
                )
                symbol = symtab_section.body[sym]
                addend = rel.addend? ? rel.addend : 0
                target, target_offset =
                  case section.section_name.to_s
                  when /\.rela?\.text/
                    [text_section, rel.offset + start_len + text_offsets.fetch(elf_obj.object_id, 0)]
                  when /\.rela?\.data/
                    [data_section, rel.offset + data_offsets.fetch(elf_obj.object_id, 0)]
                  end
                rela_dyn_section.body << relocation
                pending_relative_relocations << { relocation:, target:, target_offset:, symbol:, addend: }
                next
              elsif (undefined = symtab.body[rel.sym]&.shndx.to_i == 0) && ALLOW_RELOCATION_TYPES.include?(rel.type)
                sym = base_index.to_i + rel.sym
                name = symtab_section.body[sym].name_string
                internally_defined = @symbols[:globals][:defined].key?(name)
                if dynamic? && undefined && !internally_defined
                  first_insertion = got_plt_offsets[sym].nil?
                  got_plt_offsets[sym] ||= got_plt_offset.tap { got_plt_offset += 8 }

                  if first_insertion
                    got_plt_body = [0]*8
                    got_plt_section.body << got_plt_body
                    rps = Caotral::Binary::ELF::Section::Rel.new.set!(
                      offset: got_plt_offsets[sym],
                      info: ((sym) << 32) | REL_TYPES[:AMD64_JUMP_SLOT]
                    )

                    name = symtab_section.body[sym].name_string
                    dynstr_index = dynstr.body.offset_of(name)
                    if dynstr_index.nil?
                      dynstr.body.names += name + "\0"
                      dynsym.body << Caotral::Binary::ELF::Section::Symtab.new.set!(
                        name: dynstr.body.offset_of(name),
                        info: (1 << 4) | 2,
                      )
                    end
                    rela_plt_section.body << rps
                    pltx = [0xff, 0x25, 0, 0, 0, 0, 0x68, 0, 0, 0, 0, 0xe9, 0, 0, 0, 0]
                    plt_section.body << pltx
                  end
                end
              elsif GOT_RELOCATION_TYPES.include?(rel.type)
                unless dynamic?
                  raise Caotral::Binary::ELF::Error, "relocation #{rel.type_name} requires dynamic output"
                end

                first_insertion = !got_offsets.key?(sym)
                if first_insertion
                  slot_offset = got_section.body.size * 8
                  got_offsets[sym] = slot_offset
                  got_section.body << ([0] * 8)

                  glob_dat = Caotral::Binary::ELF::Section::Rel.new.set!(
                    offset: slot_offset,
                    info: (0 << 32) | REL_TYPES[:AMD64_GLOB_DAT],
                    addend: 0
                  )

                  rela_dyn_section.body << glob_dat

                  symbol = symtab_section.body[sym]
                  name = symbol.name_string
                  name_offset = dynstr.body.offset_of(name)
                  if name_offset.nil?
                    dynstr.body.names += name + "\0"
                    name_offset = dynstr.body.offset_of(name)
                  end
                  unless dynsym.index_by_name_offset(name_offset)
                    dynsym.body<< Caotral::Binary::ELF::Section::Symtab.new.set!(
                      name: name_offset,
                      info: symbol.info,
                    )
                  end

                  pending_got_relocations << { relocation: glob_dat, slot_offset:, symbol:, name_offset: }
                end
              elsif UNSUPPORTED_REL_TYPES.include?(rel.type)
                raise Caotral::Binary::ELF::Error, "unsupported relocation type: #{rel.type_name}"
              end

              offset = case section.section_name.to_s
                       when ".rela.text", ".rel.text"
                         rel.offset + start_len + text_offsets.fetch(elf_obj.object_id, 0)
                       when ".rela.data", ".rel.data"
                         rel.offset + data_offsets.fetch(elf_obj.object_id, 0)
                       end
              addend = rel.addend? ? rel.addend : nil
              new_rel = Caotral::Binary::ELF::Section::Rel.new(addend: rel.addend?)
              info = (sym << 32) | rel.type
              new_rel.set!(offset:, info:, addend:)
              rel_section.body << new_rel
            end
            rel_section
          end
          rel_sections += rels
        end

        strtab_section.body.names = strtab_names.to_a.sort.join("\0") + "\0"
        sections << null_section

        _start = symtab_section.find_defined_symbol("_start")
        entry_sym = _start || symtab_section.find_defined_symbol("main")

        raise Caotral::Binary::ELF::Error, "main or _start function not found" if @executable && entry_sym.nil?
        if _start.nil?
          main_offset = entry_sym.nil? ? 0 : entry_sym.value + start_len
          start_bytes[1, 4] = num2bytes((main_offset - 5), 4) if @executable
          text_section.body.prepend(start_bytes.pack("C*"))
        end

        text_section.header.set!(
          type: 1,
          flags: 6,
          addr: vaddr,
          offset: exec_text_offset,
          size: text_section.body.bytesize,
          addralign: text_addralign
        )

        sections << text_section
        strtab_section.header.set!(type: 3, flags: 0, addralign: 1, entsize: 0)
        rodata_section.header.set!(addralign: rodata_addralign)
        sections << rodata_section
        data_section.header.set!(addralign: data_addralign)
        sections << data_section
        if dynamic?
          sections << plt_section
          sections << got_plt_section
          sections << got_section unless got_section.body.empty?
        end
        text_index = sections.index(text_section)
        symtab_section.body.each do |sym|
          next if sym.shndx == 0
          name = strtab_section.body.offset_of(sym.name_string)
          value = sym.value + (text_index == sym.shndx ? start_len : 0)
          sym.set!(name:, value:)
        end

        old_syms = symtab_section.body.dup
        symtab_section.body.sort_by! { |sym| sym.info >> 4 }
        sym_indexes = {}
        symtab_section.body.each_with_index { |sym, index| sym_indexes[sym.object_id] = index }
        sym_index_map = old_syms.each_with_index.to_h { |sym, index| [index, sym_indexes[sym.object_id]] }

        local_count = symtab_section.body.count { |sym| (sym.info >> 4) == SYMTAB_BIND[:locals] }

        symtab_section.header.set!(
          type: 2,
          flags: 0,
          info: local_count,
          addralign: 8,
          entsize: 24
        )
        sections += build_pie_sections if @pie
        if dynamic?
          @needed.each { |lib| dynstr.body.names += lib + "\0" if dynstr.body.offset_of(lib).nil? }
          sections << dynstr
          sections << dynsym
          hash_section = build_hash_section
          sections << hash_section
          sections << rela_dyn_section
          sections << rela_plt_section
          sym = sections.index(dynsym)
          rela_dyn_section.header.set!(link: sym, type: rel_type(rela_dyn_section), entsize: rel_entsize(rela_dyn_section))
          rela_plt_section.header.set!(link: sym, type: rel_type(rela_plt_section), info: ref_index(sections, got_plt_section.section_name))
          symtab_section.body.each do |sym|
            next unless [SYMTAB_BIND[:globals], SYMTAB_BIND[:weaks]].include?(sym.bind)
            next if sym.shndx == 0
            copy_sym = sym.dup
            shndx = copy_sym.shndx
            name = dynstr.body.offset_of(sym.name_string)
            if name.nil?
              dynstr.body.names += copy_sym.name_string + "\0"
              name = dynstr.body.offset_of(copy_sym.name_string)
            end
            copy_sym.name_string = sym.name_string
            dynamic_symbol_pairs << [copy_sym, sym]
            dynsym.body << copy_sym.set!(name:, shndx:, value: sym.value)
          end
          hash = Caotral::Binary::ELF::Section::Hash.new(nchain: dynsym.body.size)
          hash.bucket[0] = num2bytes(1, 4) if dynsym.body.size > 1
          dynsym.body.each_with_index do |sym, i|
            next if i == 0 || i == (dynsym.body.size - 1)
            hash.chain[i] = num2bytes(i + 1, 4)
          end
          hash_section.body = hash
          textrel = rela_dyn_section.body.any? { |rel| rel.type == REL_TYPES[:AMD64_RELATIVE] }
          dynamic_section = build_dynamic_section(dynstr:, textrel:)
          if rela_plt_section.body.size == 0 && dynamic?
            bodies = dynamic_section.body.reject { |ent| REJECT_DYNAMIC_TAGS.include?(ent.tag) }
            dynamic_section.body = bodies
          end

          sections << dynamic_section
        end
        sections << bss_section if bss_present
        sections << symtab_section
        sections << strtab_section

        rel_sections.each { |s| sections << s.dup }

        shstrtab_section.header.set!(
          type: 3,
          flags: 0,
          addralign: 1,
          entsize: 0
        )

        sections << shstrtab_section

        bss_section.header.set!(size: bss_offset, addralign: bss_addralign)

        shstrtab_section_names = [*sections.map(&:section_name), "\0"].join("\0")
        shstrtab_section.body.names = shstrtab_section_names

        section_map = Hash.new { |h, k| h[k] = {} }
        @elf_objs.each do |elf_obj|
          elf_obj.sections.each_with_index do |section, index|
            newndx = sections.index { |s| s.section_name == section.section_name }
            section_map[elf_obj][index] = newndx unless newndx.nil?
          end
        end

        sym_by_elf.each do |elf_obj, syms|
          syms.each do |sym|
            next if sym.shndx == 0
            shndx = section_map[elf_obj][sym.shndx]
            sym.set!(shndx:)
          end
        end

        dynamic_symbol_pairs.each { |copy_sym, sym| copy_sym.set!(shndx: sym.shndx) }

        defined_global_index = {}
        symtab_section.body.each_with_index do |sym, index|
          next unless sym.bind == SYMTAB_BIND[:globals]
          next if sym.shndx == 0
          defined_global_index[sym.name_string] ||= index
        end

        got_plt_offsets = reassign_offset_index(got_plt_offsets, sym_index_map)
        got_offsets = reassign_offset_index(got_offsets, sym_index_map)
        got_offsets = got_offsets.transform_keys do |idx|
          sym = symtab_section.body.fetch(idx)
          sym.shndx == 0 ? defined_global_index.fetch(sym.name_string, idx) : idx
        end
        rela_plt_section.body.each do |rel|
          new_index = sym_index_map[rel.sym]
          next if new_index.nil?
          rel.set!(info: (new_index << 32) | rel.type)
        end

        rel_sections.each do |rel_section|
          rel_section.body.each do |rel|
            orig_sym = old_syms[rel.sym]
            next if orig_sym.nil?
            name = orig_sym.name_string
            new_index = if orig_sym.shndx == 0 && defined_global_index.key?(name)
                          defined_global_index[orig_sym.name_string]
                        else
                          sym_index_map[rel.sym]
                        end
            next if new_index.nil?
            rel.set!(info: (new_index << 32) | rel.type)
          end

          rel_section.header.set!(
            type: rel_type(rel_section),
            flags: 0,
            link: sections.index(symtab_section),
            info: ref_index(sections, rel_section.section_name),
            addralign: 8,
            entsize: rel_entsize(rel_section)
          )
          rel_texts << rel_section if rel_section.section_name.to_s.start_with?(".rela.text", ".rel.text")
        end

        sections = sections.reject { |section| RELOCATION_SECTION_NAMES.any? { |name| name === section.section_name.to_s } } if @executable
        sections.each { |section| elf.sections << section }

        @linker_metadata[:got_offsets] = got_offsets
        @linker_metadata[:got_plt_offsets] = got_plt_offsets
        @linker_metadata[:pending_text_relocations] = rel_texts
        @linker_metadata[:pending_relative_relocations] = pending_relative_relocations
        @linker_metadata[:pending_got_relocations] = pending_got_relocations

        elf
      end

      def resolve_symbols! = @elf_objs.each { |elf_obj| resolve_symbol_for(elf_obj) }
      def extract_archive_members!
        resolved = Set[]
        loop do
          elfs = []
          @symbols[:globals][:undefined].each do |symbol|
            archive = implement_symbol_archive(symbol)
            next if archive.nil?
            offset = archive.symbol_offset(symbol)
            member = archive.find_member_by_offset(offset)
            next if member.nil?
            next unless resolved.add?(member)
            elfs << member.read.elf
          end
          break if elfs.empty?
          elfs.each { |elf| resolve_symbol_for(elf) }
          @elf_objs += elfs
        end
      end

      private

      def implement_symbol_archive(symbol) = @archives.find { |archive| archive.symbol_tables.any? { |symbol_table| symbol_table.names.include?(symbol) } }

      def resolve_symbol_for(elf_obj)
        elf_obj.find_by_name(".symtab").body.each do |symtab|
          name = symtab.name_string
          next if name.empty?
          info = symtab.info
          bind = BIND_BY_VALUE.fetch(info >> 4)
          if bind == :globals
            if symtab.shndx == 0
              @symbols[bind][:undefined] << name unless @symbols[bind][:defined].include?(name)
            else
              if @symbols[bind][:defined].keys.include?(name)
                raise Caotral::Binary::ELF::Error,"cannot add into globals: #{name}"
              end
              @symbols[bind][:undefined].delete(name)
              @symbols[bind][:defined][name] = symtab.shndx
            end
          else
            @symbols[bind] << name
          end
        end
      end

      def build_shared_dynamic_sections
        dynstr_section = Caotral::Binary::ELF::Section.new(
          body: Caotral::Binary::ELF::Section::Strtab.new("\0".b),
          section_name: ".dynstr",
          header: Caotral::Binary::ELF::SectionHeader.new
        )

        dynstr_section.header.set!(type: SHT[:strtab], flags: SHF[:ALLOC], addralign: 1, entsize: 0)

        dynsym_section = Caotral::Binary::ELF::Section.new(
          body: [Caotral::Binary::ELF::Section::Symtab.new],
          section_name: ".dynsym",
          header: Caotral::Binary::ELF::SectionHeader.new
        )

        dynsym_section.extend(SymbolTableMethods)

        dynsym_section.header.set!(info: 1, type: SHT[:dynsym], flags: SHF[:ALLOC], addralign: 8, entsize: 24)

        [dynstr_section, dynsym_section,]
      end

      def build_pie_sections
        interp_section = Caotral::Binary::ELF::Section.new(
          body: "/lib64/ld-linux-x86-64.so.2\0".b,
          section_name: ".interp",
          header: Caotral::Binary::ELF::SectionHeader.new
        )

        interp_section.header.set!(type: SHT[:progbits], addralign: 1, flags: SHF[:ALLOC], entsize: 0)
        [interp_section]
      end

      def build_hash_section
        hash_section = Caotral::Binary::ELF::Section.new(
          body: Caotral::Binary::ELF::Section::Hash.new(nchain: 1),
          section_name: ".hash",
          header: Caotral::Binary::ELF::SectionHeader.new
        )

        hash_section.header.set!(type: SHT[:hash], flags: SHF[:ALLOC], addralign: 4, entsize: 4)
        hash_section
      end

      def build_dynamic_section(dynstr:, textrel:)
        tag_types = Caotral::Binary::ELF::Section::Dynamic::TAG_TYPES
        dynamic_section = Caotral::Binary::ELF::Section.new(
          body: [
            *@needed.map { |lib| SectionDynamic.new.set!(tag: tag_types[:NEEDED], un: dynstr.body.offset_of(lib)) },
            SectionDynamic.new.set!(tag: tag_types[:PLTRELSZ]),
            SectionDynamic.new.set!(tag: tag_types[:PLTGOT]),
            SectionDynamic.new.set!(tag: tag_types[:HASH]),
            SectionDynamic.new.set!(tag: tag_types[:RELA]),
            SectionDynamic.new.set!(tag: tag_types[:RELASZ]),
            SectionDynamic.new.set!(tag: tag_types[:RELAENT], un: 24),
            SectionDynamic.new.set!(tag: tag_types[:STRTAB]),
            SectionDynamic.new.set!(tag: tag_types[:STRSZ]),
            SectionDynamic.new.set!(tag: tag_types[:SYMTAB]),
            SectionDynamic.new.set!(tag: tag_types[:SYMENT], un: 24),
            SectionDynamic.new.set!(tag: tag_types[:PLTREL]),
            textrel ? SectionDynamic.new.set!(tag: tag_types[:TEXTREL]) : nil,
            SectionDynamic.new.set!(tag: tag_types[:JMPREL]),
            SectionDynamic.new
          ].compact,
          section_name: ".dynamic",
          header: Caotral::Binary::ELF::SectionHeader.new
        )

        dynamic_section.header.set!(type: SHT[:dynamic], flags: SHF[:ALLOC] | SHF[:WRITE], addralign: 8, entsize: 16)
        dynamic_section
      end

      def reassign_offset_index(old, sym_index_map)
        old.each_with_object({}) do |(old_index, offset), offsets|
          new_index = sym_index_map[old_index]
          offsets[new_index] = offset unless new_index.nil?
        end
      end

      def ref_index(sections, section_name)
        raise Caotral::Binary::ELF::Error, "invalid section name: #{section_name}" if section_name.nil?
        ref_names = "." + section_name.split(".").filter { |sn| !sn.empty? && sn != "rel" && sn != "rela" }.join(".")
        ref = sections.find { |s| ref_names === s.section_name.to_s }
        sections.index(ref)
      end

      def rel_type(section) = section.section_name&.start_with?(".rela.") ? 4 : 9
      def rel_entsize(section) = section.section_name&.start_with?(".rela.") ? 24 : 16
      def align_up(val, align) = (val + align - 1) / align * align

      def dynamic? = @shared || @pie
    end
  end
end
