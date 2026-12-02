# frozen_string_literal: true

require "json"
require "minitest/autorun"
require "stringio"
require "time"
require "tmpdir"
require "zlib"
require_relative "../bench/score"

class TestBenchScore < Minitest::Test
  BASE_EPOCH = Time.iso8601("2026-01-01T00:00:00Z").to_f

  def iso_at(offset_sec)
    Time.at(BASE_EPOCH + offset_sec).utc.iso8601(3)
  end

  def pt(metric, offset_sec, value, tags = {})
    JSON.generate(
      "metric" => metric,
      "type" => "Point",
      "data" => {
        "time" => iso_at(offset_sec),
        "value" => value,
        "tags" => tags
      }
    )
  end

  def write_gz_samples(dir, lines, start_utc: nil, meta: nil)
    File.write(File.join(dir, "start-utc.txt"), "#{start_utc}\n") if start_utc
    File.write(File.join(dir, "meta.json"), JSON.pretty_generate(meta)) if meta
    gz_path = File.join(dir, "samples.json.gz")
    Zlib::GzipWriter.open(gz_path) do |gz|
      gz.puts(JSON.generate("type" => "Metric", "metric" => "http_req_duration", "data" => {}))
      lines.each { |line| gz.puts(line) }
    end
    gz_path
  end

  def test_steady_phase_filtering_tiebreak_percentiles_and_drops
    Dir.mktmpdir do |dir|
      lines = []
      # Setup points MUST be ignored for duration/failed/checks, but drops MUST be counted.
      lines << pt("http_req_duration", 0.1, 999.0, "phase" => "setup")
      lines << pt("http_req_failed", 0.1, 1, "phase" => "setup")
      lines << pt("checks", 0.1, 0, "phase" => "setup")
      lines << pt("dropped_iterations", 0.2, 2, "phase" => "setup")

      # Window 0 [0, 10): 4 successes + 1 failure; durations [10, 20, 30, 40, 50] (includes failure!).
      [10.0, 20.0, 30.0, 40.0].each_with_index do |dur, i|
        lines << pt("http_req_duration", 1.0 + i, dur, "phase" => "load")
        lines << pt("http_req_failed", 1.0 + i, 0, "phase" => "load")
      end
      lines << pt("http_req_duration", 5.5, 50.0, "phase" => "load")
      lines << pt("http_req_failed", 5.5, 1, "phase" => "load")
      lines << pt("dropped_iterations", 6.0, 3, "phase" => "load")

      # Window 1 [10, 20): tied at 4 successes; earliest window (Window 0) must win.
      [1.0, 2.0, 3.0, 4.0].each_with_index do |dur, i|
        lines << pt("http_req_duration", 11.0 + i, dur, "phase" => "load")
        lines << pt("http_req_failed", 11.0 + i, 0, "phase" => "load")
      end

      # Window 2 [20, 23): partial trailing window with 10 successes MUST be excluded.
      10.times do |i|
        t = 20.1 + (i * 0.2)
        lines << pt("http_req_duration", t, 1.0, "phase" => "load")
        lines << pt("http_req_failed", t, 0, "phase" => "load")
      end
      # Unphased dropped_iterations must still be summed into total_dropped_iterations.
      lines << pt("dropped_iterations", 21.0, 5, {})

      gz_path = write_gz_samples(dir, lines, start_utc: "2026-01-01T00:00:00Z")
      res = ChirpsBenchScore.score_file(gz_path, profile: "steady", window_sec: 10, start_utc: "2026-01-01T00:00:00Z")

      assert_equal 2, res["full_windows"]
      assert_equal 0, res["window_index"]
      assert_in_delta 0.4, res["rps"], 1e-6
      assert_equal 5, res["window_duration_samples"]
      # (5 - 1) * p / 100 over [10, 20, 30, 40, 50]: p50=30.0, p95=48.0, p99=49.6
      assert_in_delta 30.0, res["p50_ms"], 1e-6
      assert_in_delta 48.0, res["p95_ms"], 1e-6
      assert_in_delta 49.6, res["p99_ms"], 1e-6
      assert_equal 1, res["total_http_failures"]
      assert_equal 10, res["total_dropped_iterations"]
      assert_equal 0, res["total_failed_checks"]
    end
  end

  def test_ramp_skips_failure_windows_and_picks_highest_zero_fail
    Dir.mktmpdir do |dir|
      lines = []
      # Window 0 [0, 10): 5 successes, 0 fails, 1 drop
      5.times { |i| lines << pt("http_req_failed", 1.0 + i, 0, "phase" => "load") }
      lines << pt("dropped_iterations", 2.0, 1, {})

      # Window 1 [10, 20): 12 successes, 0 fails, 2 drops, 1 failed check -> WINNER
      12.times { |i| lines << pt("http_req_failed", 10.5 + (i * 0.5), 0, "phase" => "load") }
      lines << pt("dropped_iterations", 12.0, 2, {})
      lines << pt("checks", 13.0, 0, "phase" => "load")
      lines << pt("checks", 13.5, 1, "phase" => "load")

      # Window 2 [20, 30): 20 successes, 1 fail -> MUST BE SKIPPED
      20.times { |i| lines << pt("http_req_failed", 20.2 + (i * 0.3), 0, "phase" => "load") }
      lines << pt("http_req_failed", 29.0, 1, "phase" => "load")
      lines << pt("dropped_iterations", 25.0, 4, {})

      # Window 3 [30, 32): partial trailing window with 30 zero-fail successes -> MUST BE EXCLUDED
      30.times { |i| lines << pt("http_req_failed", 30.05 + (i * 0.05), 0, "phase" => "load") }

      gz_path = write_gz_samples(dir, lines, start_utc: "2026-01-01T00:00:00Z")
      res = ChirpsBenchScore.score_file(gz_path, profile: "ramp", window_sec: 10, start_utc: "2026-01-01T00:00:00Z")

      assert_equal true, res["zero_failure_window_found"]
      assert_equal 3, res["full_windows"]
      assert_equal 1, res["window_index"]
      assert_in_delta 1.2, res["peak_rps"], 1e-6
      assert_equal 12, res["window_successful_requests"]
      assert_equal 2, res["window_dropped_iterations"]
      assert_equal 1, res["window_failed_checks"]
      assert_equal 1, res["total_http_failures"]
      assert_equal 7, res["total_dropped_iterations"]
    end
  end

  def test_ramp_no_zero_failure_window
    Dir.mktmpdir do |dir|
      lines = [
        pt("http_req_failed", 1.0, 0, "phase" => "load"),
        pt("http_req_failed", 2.0, 1, "phase" => "load"),
        pt("http_req_failed", 11.0, 0, "phase" => "load"),
        pt("http_req_failed", 12.0, 1, "phase" => "load"),
        pt("http_req_failed", 20.0, 0, "phase" => "load")
      ]
      gz_path = write_gz_samples(dir, lines, start_utc: "2026-01-01T00:00:00Z")
      res = ChirpsBenchScore.score_file(gz_path, profile: "ramp", window_sec: 10, start_utc: "2026-01-01T00:00:00Z")

      assert_equal false, res["zero_failure_window_found"]
      assert_nil res["window_index"]
      assert_in_delta 0.0, res["peak_rps"], 1e-6
      assert_equal 2, res["total_http_failures"]
    end
  end

  def test_start_timestamp_fallback_ignores_setup_points
    Dir.mktmpdir do |dir|
      lines = [
        pt("http_req_failed", 0.0, 0, "phase" => "setup"),
        pt("http_req_failed", 50.0, 0, "phase" => "load"),
        pt("http_req_duration", 50.0, 5.0, "phase" => "load"),
        pt("http_req_failed", 55.0, 0, "phase" => "load"),
        pt("http_req_duration", 55.0, 15.0, "phase" => "load"),
        pt("http_req_failed", 60.0, 0, "phase" => "load"),
        pt("http_req_duration", 60.0, 25.0, "phase" => "load")
      ]
      gz_path = write_gz_samples(dir, lines)
      res = ChirpsBenchScore.score_file(gz_path, profile: "steady", window_sec: 10)

      assert_equal 1, res["full_windows"]
      assert_equal 0, res["window_index"]
      assert_in_delta 0.2, res["rps"], 1e-6
      assert_in_delta 10.0, res["p50_ms"], 1e-6
    end
  end

  def test_markdown_and_json_cli_head_to_head_with_metadata
    Dir.mktmpdir do |dir|
      axum_dir = File.join(dir, "axum-dsl")
      laravel_dir = File.join(dir, "laravel-rust")
      Dir.mkdir(axum_dir)
      Dir.mkdir(laravel_dir)

      axum_lines = [
        pt("http_req_failed", 1.0, 0, "phase" => "load"),
        pt("http_req_duration", 1.0, 2.0, "phase" => "load"),
        pt("http_req_failed", 2.0, 0, "phase" => "load"),
        pt("http_req_duration", 2.0, 4.0, "phase" => "load"),
        pt("http_req_failed", 10.5, 0, "phase" => "load")
      ]
      laravel_lines = [
        pt("http_req_failed", 1.0, 0, "phase" => "load"),
        pt("http_req_duration", 1.0, 3.0, "phase" => "load"),
        pt("http_req_failed", 2.0, 0, "phase" => "load"),
        pt("http_req_duration", 2.0, 6.0, "phase" => "load"),
        pt("http_req_failed", 10.5, 0, "phase" => "load")
      ]

      write_gz_samples(
        axum_dir,
        axum_lines,
        start_utc: "2026-01-01T00:00:00Z",
        meta: {
          "peak_rss_mib" => 18.4,
          "peak_cpu_pct" => 42.5,
          "binary_mb" => 7.25,
          "image_mb" => 94.1,
          "cold_build_s" => 38.0,
          "app_loc" => 112,
          "gzip_via_proxy" => false
        }
      )
      write_gz_samples(
        laravel_dir,
        laravel_lines,
        start_utc: "2026-01-01T00:00:00Z",
        meta: {
          "peak_rss_mib" => 26.8,
          "peak_cpu_pct" => 51.0,
          "binary_mb" => 11.80,
          "image_mb" => 99.4,
          "cold_build_s" => 64.0,
          "app_loc" => 890,
          "gzip_via_proxy" => true
        }
      )

      md_out = StringIO.new
      err = StringIO.new
      code = ChirpsBenchScore.run_cli(
        ["--profile", "steady", "--format", "markdown", "--run", "axum-dsl=#{axum_dir}", "--run", "laravel-rust=#{laravel_dir}"],
        stdout: md_out,
        stderr: err
      )
      assert_equal 0, code, err.string
      md = md_out.string
      assert_includes md, "| Target | Peak Win RPS | p50 (ms) | p95 (ms) | p99 (ms) | HTTP Fails | Total Drops | Peak RSS (MiB) | Peak CPU (%) | Binary (MB) | Image (MB) | Build (s) | App LOC | Gzip |"
      assert_includes md, "| axum-dsl | 0.2 | 3.00 | 3.90 | 3.98 | 0 | 0 | 18.4 | 42.5 | 7.25 | 94.1 | 38.0 | 112 | native |"
      assert_includes md, "| laravel-rust | 0.2 | 4.50 | 5.85 | 5.97 | 0 | 0 | 26.8 | 51.0 | 11.80 | 99.4 | 64.0 | 890 | nginx-proxy |"

      json_out = StringIO.new
      code2 = ChirpsBenchScore.run_cli(
        ["--profile", "steady", "--format", "json", "--run", "axum-dsl=#{axum_dir}", "--run", "laravel-rust=#{laravel_dir}"],
        stdout: json_out,
        stderr: err
      )
      assert_equal 0, code2, err.string
      parsed = JSON.parse(json_out.string)
      assert_equal "steady", parsed["profile"]
      assert_equal 2, parsed["runs"].length
      assert_equal "axum-dsl", parsed["runs"][0]["name"]
      assert_equal 112, parsed["runs"][0]["meta"]["app_loc"]
    end
  end
end
