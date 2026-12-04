module Celerite
  # Bounded Fiber pool for the download/verify/extract stage (task-409).
  #
  # `items` are handed to at most `bound` worker Fibers; results are collected
  # in submission order, so the caller can publish strictly serially and the
  # installed tree never depends on worker scheduling. The first failure stops
  # new work: the remaining workers keep draining the queue (so the producer
  # never blocks on a full channel) but skip the block, and the outcome carries
  # that error together with every result the pool produced, so the caller can
  # dispose of all their staging directories before re-raising.
  #
  # With `bound == 1` the pool is a plain in-order loop: same work, same order,
  # no fiber hand-off. That is the `jobs = 1` (and default) path.
  class InstallWorker
    struct Outcome(R)
      # Longest prefix of successfully produced results, in submission order,
      # starting at index 0. A failure at index k leaves `results.size == k`;
      # this is the sequence a caller may publish as-is.
      getter results : Array(R)
      # Every result the pool actually produced, in submission order. Unlike
      # `results` it is not truncated at the first failure: a worker that was
      # already in flight when the failure landed still finishes its work, and
      # those results need disposal too (task-411: the staged work directory of
      # such a job used to leak because only `results` was cleaned up).
      getter produced : Array(R)
      getter error : Exception?

      def initialize(@results : Array(R), @produced : Array(R), @error : Exception?)
      end
    end

    getter bound : Int32

    def initialize(@bound : Int32)
      @bound = 1 if @bound < 1
    end

    def run(items : Array(T), &block : T -> R) : Outcome(R) forall T, R
      results = [] of R
      return Outcome(R).new(results, [] of R, nil) if items.empty?

      if @bound == 1
        items.each do |item|
          begin
            results << block.call(item)
          rescue ex
            return Outcome(R).new(results, results.dup, ex)
          end
        end
        return Outcome(R).new(results, results.dup, nil)
      end

      size = Math.min(@bound, items.size)
      queue = Channel({Int32, T}).new(size)
      slots = Array(Channel(R)).new(items.size) { Channel(R).new(1) }
      done = Channel(Nil).new(size)
      state = Mutex.new
      cancelled = false
      failure : Exception? = nil

      size.times do
        spawn do
          loop do
            job = queue.receive?
            break if job.nil?
            index, item = job
            next if state.synchronize { cancelled }
            begin
              slots[index].send(block.call(item))
            rescue ex
              state.synchronize do
                unless cancelled
                  cancelled = true
                  failure = ex
                end
              end
            end
          end
          done.send(nil)
        end
      end

      items.each_with_index do |item, index|
        break if state.synchronize { cancelled }
        queue.send({index, item})
      end
      queue.close

      size.times { done.receive }

      # Every worker has stopped, so no slot can receive another value. Closing
      # the slots turns the ones a failure skipped into `nil` instead of an
      # unbounded wait.
      slots.each(&.close)

      prefix = [] of R
      produced = [] of R
      prefix_open = true
      items.size.times do |index|
        value = slots[index].receive?
        if value.nil?
          # The failure index and any item the feeder never queued. Keep
          # scanning: later indices can still hold results from workers that
          # were in flight when the failure landed.
          prefix_open = false
          next
        end
        produced << value
        prefix << value if prefix_open
      end

      error = failure
      if error.nil? && prefix.size != items.size
        error = Error.new("install worker pool dropped #{items.size - prefix.size} job(s)")
      end
      Outcome(R).new(prefix, produced, error)
    end
  end
end
