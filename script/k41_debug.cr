require "../src/celerite/ruby_vm"

# K4.1 stepwise probe: find exactly which pre-init step the interpreter dies on.
STDOUT.sync = true
STDERR.sync = true

puts "s1: start"
prog = PROGRAM_NAME # keep the String alive: to_unsafe points into its buffer
argv_buf = [prog.to_unsafe, Pointer(UInt8).null]
argc = argv_buf.size - 1
argv_ptr = argv_buf.to_unsafe
LibRuby.rb_w32_sysinit(pointerof(argc), pointerof(argv_ptr))
GC.collect unless argv_buf.empty? # force a collection while argv is still pinned
puts "s2: rb_w32_sysinit ok"

anchor = 0_u64
LibRuby.ruby_init_stack(pointerof(anchor))
puts "s3: ruby_init_stack ok"

LibRuby.ruby_init
puts "s4: ruby_init ok"

LibRuby.ruby_init_loadpath
puts "s5: ruby_init_loadpath ok"

LibRuby.rb_require("rubygems".to_unsafe)
puts "s6: rb_require(rubygems) ok"

puts "direct=#{Celerite::RubyVm.direct_count_specs}"
puts "funcall=#{Celerite::RubyVm.funcall_count_specs}"
puts "done"
