# K4.1 spike (M10-plan §3.1): minimal CRuby C API surface driven from
# Crystal. Evidence: docs/roadmap-evidence/M10-k41-minimal-loop.md
#
# Link shape (probed on this host; see evidence doc §2):
#   - import lib: C:/Ruby40-x64/lib/libx64-ucrt-ruby400.dll.a
#   - RbConfig: LIBRUBYARG=-lx64-ucrt-ruby400, ENABLE_SHARED=yes
#   - runtime: x64-ucrt-ruby400.dll resolved from PATH (C:\Ruby40-x64\bin)
#   - VALUE/ID are uintptr_t (ruby/value.h:40,52), 64-bit on this target
#
# Only rb_funcallv is bound: rb_funcall itself is variadic in C and is not
# callable from Crystal; rb_funcallv is the documented non-variadic form.

@[Link(ldflags: "-LC:/Ruby40-x64/lib -lx64-ucrt-ruby400")]
lib LibRuby
  alias VALUE = LibC::SizeT
  alias ID = LibC::SizeT

  # Windows-only pre-init hook (Ruby's ruby_sysinit -> rb_w32_sysinit).
  # Required before ruby_init when embedding CRuby in a foreign executable on
  # Windows; skipping it made ruby_init() die with an access violation at
  # 0x38 inside Ruby's thread/sleep setup. See evidence doc §3.
  fun rb_w32_sysinit(argc : Int32*, argv : UInt8***) : Void

  # Equivalent of the C macro RUBY_INIT_STACK: records the address of a local
  # in the caller's frame as the interpreter's stack base. Required together
  # with rb_w32_sysinit before ruby_init when embedding on Windows; with only
  # one of the two, ruby_init() still faults (measured, see evidence doc §3).
  fun ruby_init_stack(addr : Void*) : Void

  fun ruby_init : Void
  fun ruby_init_loadpath : Void
  fun ruby_cleanup(ex : Int32) : Int32

  fun rb_require(name : UInt8*) : VALUE
  fun rb_intern(name : UInt8*) : ID
  fun rb_funcallv(recv : VALUE, mid : ID, argc : Int32, argv : VALUE*) : VALUE
  fun rb_eval_string(str : UInt8*) : VALUE
  fun rb_const_get(mod : VALUE, id : ID) : VALUE
  fun rb_num2int(val : VALUE) : Int32
  fun rb_num2ll(val : VALUE) : Int64
  fun rb_errinfo : VALUE
  fun rb_string_value_cstr(str : VALUE*) : UInt8*
end

module Celerite
  module RubyVm
    @@nil_value : LibRuby::VALUE?

    # Cached Qnil: rb_errinfo returns Qnil when no exception is pending.
    def self.nil_value : LibRuby::VALUE
      @@nil_value ||= LibRuby.rb_eval_string("nil".to_unsafe)
    end

    # ruby_init + ruby_init_loadpath + rb_require("rubygems").
    #
    # On Windows the interpreter must be told about argv before ruby_init:
    # Ruby's own winmain calls ruby_sysinit() there, which forwards to
    # rb_w32_sysinit(). Without it ruby_init() faults (observed: C0000005 at
    # 0x38, top frame "Sleep" inside x64-ucrt-ruby400.dll). We fabricate a
    # minimal argv: [program name, NULL].
    def self.boot! : Nil
      sysinit_once
      stack_anchor = 0_u64
      LibRuby.ruby_init_stack(pointerof(stack_anchor))
      LibRuby.ruby_init
      LibRuby.ruby_init_loadpath
      LibRuby.rb_require("rubygems".to_unsafe)
      raise_unless_ok!("boot")
    end

    @@sysinit_done = false

    private def self.sysinit_once : Nil
      return if @@sysinit_done
      @@sysinit_done = true
      argv_buf = [PROGRAM_NAME.to_unsafe, Pointer(UInt8).null]
      argc = argv_buf.size - 1
      argv_ptr = argv_buf.to_unsafe
      LibRuby.rb_w32_sysinit(pointerof(argc), pointerof(argv_ptr))
    end

    def self.raised? : Bool
      LibRuby.rb_errinfo != nil_value
    end

    def self.raise_unless_ok!(label : String) : Nil
      err = LibRuby.rb_errinfo
      return if err == nil_value
      ptr = LibRuby.rb_string_value_cstr(pointerof(err))
      len = LibC.strlen(ptr)
      raise "#{label}: #{String.new(ptr, len)}"
    end

    # Gem::Specification.to_a via rb_funcallv (criterion A round-trip).
    def self.funcall_count_specs : Int64
      spec_cls = LibRuby.rb_eval_string("Gem::Specification".to_unsafe)
      arr = LibRuby.rb_funcallv(spec_cls, LibRuby.rb_intern("to_a".to_unsafe), 0, Pointer(LibRuby::VALUE).null)
      raise_unless_ok!("to_a")
      len = LibRuby.rb_funcallv(arr, LibRuby.rb_intern("length".to_unsafe), 0, Pointer(LibRuby::VALUE).null)
      raise_unless_ok!("length")
      LibRuby.rb_num2ll(len)
    end

    # Same value computed directly inside the VM (the reference side).
    def self.direct_count_specs : Int64
      value = LibRuby.rb_eval_string("Gem::Specification.to_a.length".to_unsafe)
      raise_unless_ok!("direct")
      LibRuby.rb_num2ll(value)
    end

    def self.spec_array : LibRuby::VALUE
      spec_cls = LibRuby.rb_eval_string("Gem::Specification".to_unsafe)
      arr = LibRuby.rb_funcallv(spec_cls, LibRuby.rb_intern("to_a".to_unsafe), 0, Pointer(LibRuby::VALUE).null)
      raise_unless_ok!("to_a")
      arr
    end

    def self.marshal : LibRuby::VALUE
      LibRuby.rb_eval_string("Marshal".to_unsafe)
    end

    def self.marshal_dump(value : LibRuby::VALUE) : LibRuby::VALUE
      argv = [value] of LibRuby::VALUE
      dumped = LibRuby.rb_funcallv(marshal, LibRuby.rb_intern("dump".to_unsafe), 1, argv.to_unsafe)
      raise_unless_ok!("Marshal.dump")
      dumped
    end

    def self.marshal_load(value : LibRuby::VALUE) : LibRuby::VALUE
      argv = [value] of LibRuby::VALUE
      loaded = LibRuby.rb_funcallv(marshal, LibRuby.rb_intern("load".to_unsafe), 1, argv.to_unsafe)
      raise_unless_ok!("Marshal.load")
      loaded
    end

    def self.value_bytesize(value : LibRuby::VALUE) : Int64
      size = LibRuby.rb_funcallv(value, LibRuby.rb_intern("bytesize".to_unsafe), 0, Pointer(LibRuby::VALUE).null)
      raise_unless_ok!("bytesize")
      LibRuby.rb_num2ll(size)
    end

    def self.cleanup! : Int32
      LibRuby.ruby_cleanup(0)
    end
  end
end
