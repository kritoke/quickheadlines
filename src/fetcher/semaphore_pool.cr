require "../constants"

# Concurrency limit for per-feed fetcher fibers: a buffered channel
# pre-filled with `limit` permits. `release` runs in an `ensure`, so
# permits cannot leak. A fetch that hangs past its timeout has its permit
# reclaimed by the waiter (see Permit), so hung requests can never starve
# all later fetches.
module RefreshLoop
  class SemaphorePool
    DEFAULT_LIMIT = QuickHeadlines::Constants::CONCURRENCY

    getter limit : Int32

    def initialize(@limit : Int32 = DEFAULT_LIMIT)
      @channel = Channel(Nil).new(@limit)
      @limit.times { @channel.send(nil) }
    end

    def acquire : Nil
      @channel.receive
    end

    def release : Nil
      @channel.send(nil)
    end

    # A held permit whose `release` is idempotent, so both the fetch fiber
    # and a timed-out waiter can release it without returning two permits.
    class Permit
      def initialize(@pool : SemaphorePool)
        @released = Atomic(Bool).new(false)
      end

      def release : Nil
        @pool.release unless @released.swap(true)
      end

      def released? : Bool
        @released.get
      end
    end

    # Waits at most `wait` for a permit; nil if none became free.
    def acquire?(wait : Time::Span) : Permit?
      select
      when @channel.receive
        Permit.new(self)
      when timeout(wait)
        nil
      end
    end
  end
end
