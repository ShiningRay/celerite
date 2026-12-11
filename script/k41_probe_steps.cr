require "../src/celerite/ruby_vm"

# K4.1 spike-2 / H2: locate the exact step that faults in a Crystal host.
# Steps mirror the C host matrix that succeeds (rb_w32_sysinit + ruby_init_stack
# + ruby_init), printing a marker after each so the failing call is unambiguous.
STDOUT.sync = true

puts "p1: start"
prog = PROGRAM_NAME
argv_buf = [prog.to_unsafe, Pointer(UInt8).null]
argc = argv_buf.size - 1
argv_ptr = argv_buf.to_unsafe
LibRuby.rb_w32_sysinit(pointerof(argc), pointerof(argv_ptr))
puts "p2: rb_w32_sysinit ok"

anchor = 0_u64
LibRuby.ruby_init_stack(pointerof(anchor))
puts "p3: ruby_init_stack ok"

LibRuby.ruby_init
puts "p4: ruby_init ok"

LibRuby.ruby_init_loadpath
LibRuby.rb_require("rubygems".to_unsafe)
puts "p5: rubygems ok"
puts "direct=#{Celerite::RubyVm.direct_count_specs}"
puts "funcall=#{Celerite::RubyVm.funcall_count_specs}"
puts "done"
