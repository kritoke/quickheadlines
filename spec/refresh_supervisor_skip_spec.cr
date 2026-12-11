require "./spec_helper"
require "../src/fetcher/refresh_supervisor"

# Test hooks: reach the private guard without running the spawn loop.
class RefreshLoop::Supervisor
  getter stuck_skips : Int32

  def mark_worker_alive_for_test : Nil
    @worker_alive.set(true)
  end

  def worker_alive? : Bool
    @worker_alive.get
  end

  def run_timed_refresh_for_test : Float64
    run_timed_refresh
  end
end

describe "RefreshLoop::Supervisor worker_alive guard" do
  it "skips the cycle without starting a refresh while the previous worker is alive" do
    config_path = File.join(Dir.tempdir, "qh_skip_#{Process.pid}_#{rand(100000)}.yml")
    File.write(config_path, "cache_dir: #{Dir.tempdir}\nfeeds: []\n")
    config = Config.from_yaml(File.read(config_path))
    cache = create_test_feed_cache
    supervisor = RefreshLoop::Supervisor.new(config, config_path, cache, DatabaseService.instance)

    StateStore.service = QuickHeadlines::Services::AppStateService.new
    StateStore.refreshing = false
    supervisor.mark_worker_alive_for_test

    2.times { supervisor.run_timed_refresh_for_test.should eq(0.0) }
    supervisor.stuck_skips.should eq(2)
    StateStore.refreshing?.should be_false
  ensure
    File.delete(config_path) if config_path && File.exists?(config_path)
  end

  it "abandons a wedged worker after STUCK_WORKER_EXIT_AFTER_SKIPS and refreshes again" do
    config_path = File.join(Dir.tempdir, "qh_skip_#{Process.pid}_#{rand(100000)}.yml")
    File.write(config_path, "cache_dir: #{Dir.tempdir}\nfeeds: []\nrefresh_minutes: 10\n")
    config = Config.from_yaml(File.read(config_path))
    cache = create_test_feed_cache
    supervisor = RefreshLoop::Supervisor.new(config, config_path, cache, DatabaseService.instance)

    StateStore.service = QuickHeadlines::Services::AppStateService.new
    supervisor.escalate_exit = false
    supervisor.mark_worker_alive_for_test

    (QuickHeadlines::Constants::STUCK_WORKER_EXIT_AFTER_SKIPS - 1).times do
      supervisor.run_timed_refresh_for_test.should eq(0.0)
    end
    # Next cycle starts a fresh worker (empty feed list finishes at once).
    supervisor.run_timed_refresh_for_test
    supervisor.stuck_skips.should eq(0)
    supervisor.worker_alive?.should be_false
  ensure
    File.delete(config_path) if config_path && File.exists?(config_path)
  end
end

class RefreshLoop::Supervisor
  def abandoned_workers_for_test=(n : Int32) : Nil
    @abandoned_workers.set(n)
  end
end

describe "RefreshLoop::Supervisor abandoned-worker cap" do
  it "stops starting workers once MAX_ABANDONED_WORKERS are still running" do
    config_path = File.join(Dir.tempdir, "qh_skip_#{Process.pid}_#{rand(100000)}.yml")
    File.write(config_path, "cache_dir: #{Dir.tempdir}\nfeeds: []\nrefresh_minutes: 10\n")
    config = Config.from_yaml(File.read(config_path))
    supervisor = RefreshLoop::Supervisor.new(config, config_path, create_test_feed_cache, DatabaseService.instance)
    StateStore.service = QuickHeadlines::Services::AppStateService.new
    supervisor.escalate_exit = false
    supervisor.abandoned_workers_for_test = QuickHeadlines::Constants::MAX_ABANDONED_WORKERS
    supervisor.mark_worker_alive_for_test

    (QuickHeadlines::Constants::STUCK_WORKER_EXIT_AFTER_SKIPS + 2).times do
      supervisor.run_timed_refresh_for_test.should eq(0.0)
    end
    supervisor.worker_alive?.should be_true
  ensure
    File.delete(config_path) if config_path && File.exists?(config_path)
  end
end
