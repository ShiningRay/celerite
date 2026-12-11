# K4.1 spike (M10-plan §3.6): Crystal-side C ABI surface, loaded by a Ruby
# host through Fiddle. Mirrors the exported entry points named in the plan:
# crystal_init / one Crystal call / crystal_shutdown.
#
# Built as a shared library (not linked into the celerite binary):
#   crystal build --link-flags "-shared" -Dwithout_main \
#     src/celerite/ruby_vm/spike_lib.cr -o bin/k41_spike_lib.dll
#
# Evidence: docs/roadmap-evidence/M10-k41-minimal-loop.md

fun crystal_init : LibC::Int
  GC.init
  Crystal.init_runtime
  0
end

# One Crystal call, exercised by the Ruby-side client.
fun crystal_add(a : LibC::Int, b : LibC::Int) : LibC::Int
  a + b
end

fun crystal_shutdown : LibC::Int
  status = Crystal::AtExitHandlers.run 0, nil
  STDOUT.flush
  STDERR.flush
  status
end
