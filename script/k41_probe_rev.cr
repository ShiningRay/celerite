require "../src/celerite/ruby_vm"
STDOUT.sync = true
puts "q1: start"
anchor = 0_u64
LibRuby.ruby_init_stack(pointerof(anchor))
puts "q2: ruby_init_stack ok (Crystal->libruby chain works)"
prog = PROGRAM_NAME
argv_buf = [prog.to_unsafe, Pointer(UInt8).null]
argc = argv_buf.size - 1
argv_ptr = argv_buf.to_unsafe
LibRuby.rb_w32_sysinit(pointerof(argc), pointerof(argv_ptr))
puts "q3: rb_w32_sysinit ok"
LibRuby.ruby_init
puts "q4: ruby_init ok"