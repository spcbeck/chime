module Chime
  module Parallel
    MAX_DEFAULT_JOBS = 12
    @@active_pool = Atomic(Int32).new(0)
    {% if flag?(:execution_context) %}
      @@pool : Fiber::ExecutionContext::Parallel? = nil

      private def self.acquire_pool(worker_count : Int32) : Fiber::ExecutionContext::Parallel
        if pool = @@pool
          pool.resize(worker_count) if pool.capacity < worker_count
          pool
        else
          Fiber::ExecutionContext::Parallel.new("chime-workers", maximum: worker_count).tap do |pool|
            @@pool = pool
          end
        end
      end
    {% end %}

    private record Box(V), value : V

    def self.default_jobs : Int32
      cpus = System.cpu_count.to_i32
      Math.min(MAX_DEFAULT_JOBS, Math.max(1, cpus))
    end

    def self.map(
      items : Array(T),
      jobs : Int32 = default_jobs,
      &block : T -> R
    ) : Array(R) forall T, R
      raise ValidationError.new("Job count must be >= 1 (got #{jobs})") if jobs < 1
      return [] of R if items.empty?

      worker_count = {jobs, items.size}.min
      {% if flag?(:execution_context) %}
        if worker_count > 1 && @@active_pool.compare_and_set(0, 1)[1]
          begin
            ctx = acquire_pool(worker_count)
            results = Array(Box(R)?).new(items.size, nil)
            errors = Array(Exception?).new(items.size, nil)
            next_idx = Atomic(Int32).new(0)
            done = Channel(Nil).new(worker_count)

            worker_count.times do
              ctx.spawn do
                begin
                  loop do
                    idx = next_idx.add(1)
                    break if idx >= items.size
                    begin
                      results[idx] = Box(R).new(block.call(items[idx]))
                    rescue ex : Exception
                      errors[idx] = ex
                    end
                  end
                ensure
                  done.send(nil)
                end
              end
            end

            worker_count.times { done.receive }
            errors.each { |err| raise err if err }
            return results.map { |box| box ? box.value : raise Error.new("Missing parallel worker result") }
          ensure
            @@active_pool.set(0)
          end
        end
      {% end %}

      items.map { |item| block.call(item) }
    end
  end
end
