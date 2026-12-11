require "../src/celerite/ruby_vm"

# K4.1 isolation probe: boot libruby in a Crystal process with the Boehm GC
# disabled at compile time (-Dgc_none). If this succeeds while the default
# (libgc) build crashes, the SIGSEGV at 0x38 is a libgc<->CRuby interaction,
# not a binding defect. Diagnostic only; not a product configuration.
LibRuby.ruby_init
LibRuby.ruby_init_loadpath
LibRuby.rb_require("rubygems".to_unsafe)
puts "direct=#{Celerite::RubyVm.direct_count_specs}"
puts "funcall=#{Celerite::RubyVm.funcall_count_specs}"
puts "done"
