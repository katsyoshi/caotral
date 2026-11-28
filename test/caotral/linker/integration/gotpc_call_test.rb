require_relative "../../../test_suite"

class Caotral::Linker::GOTPCRelTest < Test::Unit::TestCase
  include CommonSetupHelper

  def test_raise_error_for_unsupported_gotpcrel
    @generated.concat(["libtmp.so", "libtmp.so.o"])
    file = "sample/C/gotpcrel-call.c"
    IO.popen(["gcc", "-fno-plt", "-c", file, "-o", "libtmp.so.o"]).close

    err = assert_raise(Caotral::Binary::ELF::Error) do
      Caotral::Linker.link!(inputs: ["libtmp.so.o"], output: "libtmp.so", linker: "self", pie: true)
    end
    assert_match("AMD64_GOTPCRELX", err.message)
  end

  def test_gotpcrel
    input = "./sample/klass.rb"
    asm = "libklass.s"
    obj = "libklass.o"
    output = "libklass.so"
    @generated = [asm, obj, output]

    Caotral::Compiler.compile!(input:, output: asm, shared: true)
    Caotral::Assembler.assemble!(input: asm, output: obj, shared: true, assembler: "as")
    inputs = [obj]

    Caotral::Linker.link!(inputs:, output:, shared: true)
    elf = Caotral::Binary::ELF::Reader.read!(input: output)

    got = elf.find_by_name(".got")
  end
end
