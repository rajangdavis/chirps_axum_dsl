#!/usr/bin/env ruby
# frozen_string_literal: true

# Pure stdlib Ruby scorer for k6 NDJSON output (`samples.json.gz`), implementing
# the exact 10-second window ramp & steady rules of
# laravel/laravel-framework-benchmarking-2026:
#   - Filter http_req_duration, http_req_failed, checks to data.tags.phase == "load"
#   - Sum dropped_iterations across ALL points (unfiltered by phase)
#   - Bucket into non-overlapping W-second windows (default 10s) from start-utc.txt
#     (or first phase == "load" point timestamp when start-utc.txt is absent)
#   - Ramp: highest successful-request full window with zero http_req_failed == 1
#   - Steady: highest successful-request full window (earliest on tie); p50/p95/p99
#     over that window's http_req_duration points (including failures) via linear
#     interpolation at zero-based position (n - 1) * percentile / 100.0

require "json"
require "optparse"
require "time"
require "zlib"

module ChirpsBenchScore
  WindowBucket = Struct.new(
    :index,
    :successes,
    :failures,
    :failed_checks,
    :dropped_iterations,
    :durations,
    keyword_init: true
  )

  module_function

  def parse_timestamp(raw)
    str = raw.to_s.strip
    raise ArgumentError, "empty timestamp" if str.empty?

    Time.iso8601(str).to_f
  rescue ArgumentError
    Time.parse(str).to_f
  end

  def gzip_file?(path)
    return true if path.end_with?(".gz")

    File.open(path, "rb") do |f|
      magic = f.read(2)
      magic == "\x1f\x8b".b
    end
  end

  def each_ndjson_line(path, &block)
    if gzip_file?(path)
      Zlib::GzipReader.open(path) do |gz|
        gz.each_line(&block)
      end
    else
      File.open(path, "r:UTF-8") do |f|
        f.each_line(&block)
      end
    end
  end

  def percentile(sorted, pct)
    return nil if sorted.empty?
    return sorted[0].to_f if sorted.length == 1

    pos = (sorted.length - 1) * (pct.to_f / 100.0)
    lo = pos.floor
    hi = pos.ceil
    return sorted[lo].to_f if lo == hi

    frac = pos - lo
    sorted[lo].to_f + (sorted[hi].to_f - sorted[lo].to_f) * frac
  end

  def phase_matches?(tags, phase_filter)
    return true if phase_filter.nil? || phase_filter == "any"

    tags.is_a?(Hash) && tags["phase"].to_s == phase_filter
  end

  def resolve_run_inputs(path_or_dir, explicit_start_utc: nil, explicit_meta: nil)
    if File.directory?(path_or_dir)
      samples_path = File.join(path_or_dir, "samples.json.gz")
      unless File.exist?(samples_path)
        alt = File.join(path_or_dir, "samples.json")
        samples_path = alt if File.exist?(alt)
      end
      dir = path_or_dir
    else
      samples_path = path_or_dir
      dir = File.dirname(path_or_dir)
    end

    raise Errno::ENOENT, "samples file not found: #{samples_path}" unless File.exist?(samples_path)

    start_utc = explicit_start_utc
    if start_utc.nil? || start_utc.to_s.strip.empty?
      start_file = File.join(dir, "start-utc.txt")
      if File.exist?(start_file)
        content = File.read(start_file).strip
        start_utc = content unless content.empty?
      end
    end

    meta = {}
    meta_file = File.join(dir, "meta.json")
    if File.exist?(meta_file)
      parsed = JSON.parse(File.read(meta_file))
      meta.merge!(parsed) if parsed.is_a?(Hash)
    end
    if explicit_meta.is_a?(Hash)
      meta.merge!(explicit_meta)
    end

    { samples_path: samples_path, start_utc: start_utc, meta: meta }
  end

  def find_first_load_timestamp(samples_path, phase_filter)
    min_ts = nil
    each_ndjson_line(samples_path) do |line|
      next if line.strip.empty?

      obj = JSON.parse(line)
      next unless obj["type"] == "Point"

      metric = obj["metric"]
      next unless metric == "http_req_duration" || metric == "http_req_failed" || metric == "checks"

      data = obj["data"]
      next unless data.is_a?(Hash)
      next unless phase_matches?(data["tags"], phase_filter)

      ts = parse_timestamp(data["time"])
      min_ts = ts if min_ts.nil? || ts < min_ts
    end
    min_ts
  end

  def score_file(samples_path, profile: "steady", window_sec: 10.0, start_utc: nil, phase: "load", allow_partial: false, name: nil, meta: {})
    profile = profile.to_s.downcase
    raise ArgumentError, "unsupported profile: #{profile}" unless profile == "steady" || profile == "ramp"
    raise ArgumentError, "window_sec must be > 0" unless window_sec.to_f > 0.0

    win = window_sec.to_f
    start_ts = if start_utc && !start_utc.to_s.strip.empty?
                 parse_timestamp(start_utc)
               else
                 find_first_load_timestamp(samples_path, phase)
               end

    buckets = {}
    get_bucket = lambda do |idx|
      buckets[idx] ||= WindowBucket.new(
        index: idx,
        successes: 0,
        failures: 0,
        failed_checks: 0,
        dropped_iterations: 0,
        durations: []
      )
    end

    total_http_successes = 0
    total_http_failures = 0
    total_failed_checks = 0
    total_dropped_iterations = 0
    max_load_ts = nil
    max_any_ts = nil

    each_ndjson_line(samples_path) do |line|
      next if line.strip.empty?

      obj = JSON.parse(line)
      next unless obj["type"] == "Point"

      metric = obj["metric"]
      data = obj["data"]
      next unless data.is_a?(Hash)

      ts_raw = data["time"]
      next if ts_raw.nil?

      ts = parse_timestamp(ts_raw)
      max_any_ts = ts if max_any_ts.nil? || ts > max_any_ts
      val = data["value"].to_f

      if metric == "dropped_iterations"
        drops = val.round == val ? val.to_i : val
        total_dropped_iterations += drops
        if start_ts && ts >= start_ts
          idx = ((ts - start_ts) / win).floor
          get_bucket.call(idx).dropped_iterations += drops
        end
        next
      end

      next unless metric == "http_req_duration" || metric == "http_req_failed" || metric == "checks"
      next unless phase_matches?(data["tags"], phase)

      max_load_ts = ts if max_load_ts.nil? || ts > max_load_ts
      idx = start_ts ? ((ts - start_ts) / win).floor : nil

      case metric
      when "http_req_failed"
        if val >= 0.5
          total_http_failures += 1
          get_bucket.call(idx).failures += 1 if idx && idx >= 0
        else
          total_http_successes += 1
          get_bucket.call(idx).successes += 1 if idx && idx >= 0
        end
      when "http_req_duration"
        get_bucket.call(idx).durations << val if idx && idx >= 0
      when "checks"
        if val < 0.5
          total_failed_checks += 1
          get_bucket.call(idx).failed_checks += 1 if idx && idx >= 0
        end
      end
    end

    end_ts = max_load_ts || max_any_ts
    sorted_indices = buckets.keys.select { |i| i >= 0 }.sort
    full_indices = if start_ts && end_ts
                     sorted_indices.select { |i| start_ts + (i + 1) * win <= end_ts + 1e-9 }
                   else
                     []
                   end

    partial_fallback = false
    candidate_indices = full_indices
    if candidate_indices.empty? && allow_partial
      candidate_indices = sorted_indices
      partial_fallback = !candidate_indices.empty?
    end

    base = {
      "name" => name || File.basename(File.dirname(samples_path)),
      "profile" => profile,
      "window_sec" => win,
      "start_utc" => start_ts ? Time.at(start_ts).utc.iso8601(3) : nil,
      "full_windows" => full_indices.length,
      "partial_window" => partial_fallback,
      "total_http_successes" => total_http_successes,
      "total_http_failures" => total_http_failures,
      "total_failed_checks" => total_failed_checks,
      "total_dropped_iterations" => total_dropped_iterations,
      "meta" => meta || {}
    }

    if profile == "ramp"
      best = nil
      candidate_indices.each do |idx|
        b = buckets[idx]
        next unless b.failures == 0 && b.successes > 0

        if best.nil? || b.successes > best.successes
          best = b
        end
      end

      if best
        base.merge(
          "zero_failure_window_found" => true,
          "peak_rps" => best.successes / win,
          "window_index" => best.index,
          "window_start_sec" => best.index * win,
          "window_end_sec" => (best.index + 1) * win,
          "window_successful_requests" => best.successes,
          "window_dropped_iterations" => best.dropped_iterations,
          "window_failed_checks" => best.failed_checks
        )
      else
        base.merge(
          "zero_failure_window_found" => false,
          "peak_rps" => 0.0,
          "window_index" => nil,
          "window_start_sec" => nil,
          "window_end_sec" => nil,
          "window_successful_requests" => 0,
          "window_dropped_iterations" => 0,
          "window_failed_checks" => 0
        )
      end
    else
      best = nil
      candidate_indices.each do |idx|
        b = buckets[idx]
        next unless b.successes > 0 || !b.durations.empty?

        if best.nil? || b.successes > best.successes
          best = b
        end
      end

      if best
        sorted_durs = best.durations.sort
        base.merge(
          "rps" => best.successes / win,
          "p50_ms" => percentile(sorted_durs, 50),
          "p95_ms" => percentile(sorted_durs, 95),
          "p99_ms" => percentile(sorted_durs, 99),
          "window_index" => best.index,
          "window_start_sec" => best.index * win,
          "window_end_sec" => (best.index + 1) * win,
          "window_successful_requests" => best.successes,
          "window_duration_samples" => sorted_durs.length,
          "window_dropped_iterations" => best.dropped_iterations,
          "window_failed_checks" => best.failed_checks
        )
      else
        base.merge(
          "rps" => 0.0,
          "p50_ms" => nil,
          "p95_ms" => nil,
          "p99_ms" => nil,
          "window_index" => nil,
          "window_start_sec" => nil,
          "window_end_sec" => nil,
          "window_successful_requests" => 0,
          "window_duration_samples" => 0,
          "window_dropped_iterations" => 0,
          "window_failed_checks" => 0
        )
      end
    end
  end

  def fmt_num(val, decimals = 2)
    return "—" if val.nil?

    format("%.#{decimals}f", val.to_f)
  end

  def fmt_int(val)
    return "—" if val.nil?

    val.to_i.to_s
  end

  def fmt_gzip(meta)
    return "—" unless meta.is_a?(Hash) && meta.key?("gzip_via_proxy")

    meta["gzip_via_proxy"] ? "nginx-proxy" : "native"
  end

  def format_markdown(results, profile:, window_sec:, title: nil)
    has_meta = results.any? { |r| r["meta"].is_a?(Hash) && !r["meta"].empty? }
    heading = title || "Head-to-Head Scoreboard (#{profile}, #{window_sec.to_i == window_sec ? window_sec.to_i : window_sec}s windows)"
    lines = ["## #{heading}", ""]

    if profile == "ramp"
      headers = ["Target", "Peak 0-Fail RPS", "Window", "Win Drops", "Win Check Fails", "Total HTTP Fails", "Total Drops"]
      align = [":---", "---:", "---:", "---:", "---:", "---:", "---:"]
    else
      headers = ["Target", "Peak Win RPS", "p50 (ms)", "p95 (ms)", "p99 (ms)", "HTTP Fails", "Total Drops"]
      align = [":---", "---:", "---:", "---:", "---:", "---:", "---:"]
    end

    if has_meta
      headers.concat(["Peak RSS (MiB)", "Peak CPU (%)", "Binary (MB)", "Image (MB)", "Build (s)", "App LOC", "Gzip"])
      align.concat(["---:", "---:", "---:", "---:", "---:", "---:", ":---"])
    end

    lines << "| #{headers.join(" | ")} |"
    lines << "| #{align.join(" | ")} |"

    results.each do |r|
      meta = r["meta"] || {}
      row = if profile == "ramp"
              win_label = r["window_index"].nil? ? "none" : "#{r["window_start_sec"].to_i}-#{r["window_end_sec"].to_i}s"
              [
                r["name"],
                fmt_num(r["peak_rps"], 1),
                win_label,
                fmt_int(r["window_dropped_iterations"]),
                fmt_int(r["window_failed_checks"]),
                fmt_int(r["total_http_failures"]),
                fmt_int(r["total_dropped_iterations"])
              ]
            else
              [
                r["name"],
                fmt_num(r["rps"], 1),
                fmt_num(r["p50_ms"], 2),
                fmt_num(r["p95_ms"], 2),
                fmt_num(r["p99_ms"], 2),
                fmt_int(r["total_http_failures"]),
                fmt_int(r["total_dropped_iterations"])
              ]
            end

      if has_meta
        row.concat([
          fmt_num(meta["peak_rss_mib"], 1),
          fmt_num(meta["peak_cpu_pct"], 1),
          fmt_num(meta["binary_mb"], 2),
          fmt_num(meta["image_mb"], 1),
          fmt_num(meta["cold_build_s"], 1),
          fmt_int(meta["app_loc"]),
          fmt_gzip(meta)
        ])
      end

      lines << "| #{row.join(" | ")} |"
    end

    if results.any? { |r| r["partial_window"] }
      lines << ""
      lines << "> Note: one or more runs lasted less than one full window and used partial-window fallback."
    end

    lines.join("\n") + "\n"
  end

  def parse_meta_arg(val)
    if File.exist?(val)
      JSON.parse(File.read(val))
    else
      JSON.parse(val)
    end
  end

  def run_cli(argv, stdout: $stdout, stderr: $stderr)
    opts = {
      profile: "steady",
      window: 10.0,
      phase: "load",
      format: "markdown",
      allow_partial: false,
      start_utc: nil,
      title: nil,
      runs: [],
      metas: {},
      default_meta: nil
    }

    parser = OptionParser.new do |o|
      o.banner = "Usage: ruby bench/score.rb [options] [--run NAME=PATH ...] [PATH ...]"
      o.on("--profile PROFILE", "Scoring profile: steady or ramp (default: steady)") { |v| opts[:profile] = v }
      o.on("--window SECONDS", Float, "Window width in seconds (default: 10)") { |v| opts[:window] = v }
      o.on("--quick", "Short-run mode: 1s windows with partial-window fallback") do
        opts[:window] = 1.0
        opts[:allow_partial] = true
      end
      o.on("--allow-partial", "Allow partial window fallback if run < window") { opts[:allow_partial] = true }
      o.on("--phase PHASE", "Phase tag filter (default: load; use 'any' to disable)") { |v| opts[:phase] = v }
      o.on("--format FORMAT", "Output format: markdown or json (default: markdown)") { |v| opts[:format] = v }
      o.on("--start-utc ISO8601", "Override start UTC timestamp") { |v| opts[:start_utc] = v }
      o.on("--title TEXT", "Custom Markdown scoreboard heading") { |v| opts[:title] = v }
      o.on("--run SPEC", "Run input as NAME=DIR_OR_FILE or DIR_OR_FILE (repeatable)") do |v|
        if v.include?("=")
          name, path = v.split("=", 2)
          opts[:runs] << [name, path]
        else
          opts[:runs] << [nil, v]
        end
      end
      o.on("--meta SPEC", "Metadata JSON or file: NAME=JSON_OR_FILE or JSON_OR_FILE") do |v|
        if v.include?("=") && !v.lstrip.start_with?("{")
          name, raw = v.split("=", 2)
          opts[:metas][name] = parse_meta_arg(raw)
        else
          opts[:default_meta] = parse_meta_arg(v)
        end
      end
    end

    positional = parser.parse(argv)
    positional.each { |p| opts[:runs] << [nil, p] }

    if opts[:runs].empty?
      stderr.puts parser.to_s
      return 2
    end

    results = opts[:runs].map do |label, path_or_dir|
      derived_name = label || (File.directory?(path_or_dir) ? File.basename(path_or_dir) : File.basename(File.dirname(path_or_dir)))
      explicit_meta = opts[:metas][derived_name] || (opts[:runs].length == 1 ? opts[:default_meta] : nil)
      resolved = resolve_run_inputs(
        path_or_dir,
        explicit_start_utc: opts[:start_utc],
        explicit_meta: explicit_meta
      )
      score_file(
        resolved[:samples_path],
        profile: opts[:profile],
        window_sec: opts[:window],
        start_utc: resolved[:start_utc],
        phase: opts[:phase],
        allow_partial: opts[:allow_partial],
        name: derived_name,
        meta: resolved[:meta]
      )
    end

    case opts[:format].to_s.downcase
    when "json"
      payload = {
        "profile" => opts[:profile],
        "window_sec" => opts[:window],
        "runs" => results
      }
      stdout.puts JSON.pretty_generate(payload)
    when "markdown", "md"
      stdout.print format_markdown(results, profile: opts[:profile], window_sec: opts[:window], title: opts[:title])
    else
      stderr.puts "unsupported format: #{opts[:format]}"
      return 2
    end

    0
  end
end

if __FILE__ == $PROGRAM_NAME
  exit ChirpsBenchScore.run_cli(ARGV)
end
