require "../src/celerite/ruby_vm"

lib LibRuby
  fun ruby_sysinit(argc : Int32*, argv : UInt8***) : Void
  fun ruby_setup : Int32
  fun ruby_options(argc : Int32, argv : UInt8**) : Void*
end

STDOUT.sync = true
mode = ENV["K41_ENTRY"]? || "wrapper"
puts "e1 mode=#{mode}"
prog = PROGRAM_NAME
argv_buf = [prog.to_unsafe, Pointer(UInt8).null]
argc = argv_buf.size - 1
argv_ptr = argv_buf.to_unsafe
anchor = 0_u64

case mode
when "wrapper"
  LibRuby.ruby_init_stack(pointerof(anchor))
  LibRuby.ruby_sysinit(pointerof(argc), pointerof(argv_ptr))
  puts "e2 ruby_sysinit wrapper ok"
  LibRuby.ruby_init
  puts "e3 ruby_init ok"
when "setup"
  LibRuby.ruby_init_stack(pointerof(anchor))
  setup = LibRuby.ruby_setup
  puts "e2 ruby_setup=#{setup}"
  LibRuby.ruby_init_loadpath
  puts "e3 loadpath ok"
else
  puts "unknown mode"
  exit 2
end
LibRuby.rb_require("rubygems".to_unsafe)
puts "e4 rubygems ok"
puts "direct=#{Celerite::RubyVm.direct_count_specs}"
puts "done"