## Head-to-Head Scoreboard (ramp, 10s windows)

| Target | Peak 0-Fail RPS | Window | Win Drops | Win Check Fails | Total HTTP Fails | Total Drops | Peak RSS (MiB) | Peak CPU (%) | Binary (MB) | Image (MB) | Build (s) | App LOC | Gzip |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| axum-dsl | 1990.8 | 1190-1200s | 0 | 0 | 0 | 0 | 14.5 | 34.7 | 5.02 | 135.3 | 0.0 | 147 | native |
| laravel-rust | 1991.1 | 1190-1200s | 0 | 0 | 0 | 0 | 15.4 | 66.1 | 31.31 | 171.2 | 1.0 | 108 | nginx-proxy |
