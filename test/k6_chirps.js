// Self-contained k6 benchmark & verification script for chirps_axum_dsl.
// Mirrors laravel/laravel-framework-benchmarking-2026 workload invariants:
//   - GET /up
//   - GET /api/v1/chirps?page=1..4 (Accept-Encoding: gzip, pagination envelope)
//   - GET /api/v1/chirps/:id (1..200, embedded author, plus 404 preflight)
//
// Usage:
//   k6 run -e BASE_URL=http://127.0.0.1:8098 -e SCENARIO=smoke  test/k6_chirps.js
//   k6 run -e BASE_URL=http://127.0.0.1:8098 -e SCENARIO=steady test/k6_chirps.js
//   k6 run -e BASE_URL=http://127.0.0.1:8098 -e SCENARIO=ramp   test/k6_chirps.js

import http from "k6/http";
import { check, fail } from "k6";

const BASE_URL = (__ENV.BASE_URL || "http://127.0.0.1:8098").replace(/\/+$/, "");
const SCENARIO = (__ENV.SCENARIO || "steady").toLowerCase();
const MAX_RPS = Number(__ENV.MAX_RPS || "2000");

function buildScenarios() {
  if (SCENARIO === "smoke") {
    return {
      smoke: {
        executor: "shared-iterations",
        vus: 1,
        iterations: 10,
        maxDuration: "30s",
      },
    };
  }
  if (SCENARIO === "ramp") {
    return {
      ramp: {
        executor: "ramping-arrival-rate",
        startRate: 1,
        timeUnit: "1s",
        preAllocatedVUs: 64,
        maxVUs: 512,
        stages: [
          { target: 50, duration: "15s" },
          { target: 250, duration: "20s" },
          { target: 1000, duration: "25s" },
          { target: MAX_RPS, duration: "30s" },
          { target: MAX_RPS, duration: "20s" },
        ],
      },
    };
  }
  return {
    steady: {
      executor: "constant-arrival-rate",
      rate: 50,
      timeUnit: "1s",
      duration: "60s",
      preAllocatedVUs: 20,
      maxVUs: 100,
    },
  };
}

export const options = {
  scenarios: buildScenarios(),
  thresholds: {
    http_req_failed: ["rate<0.01"],
    checks: ["rate>0.99"],
  },
};

const JSON_GZIP_HEADERS = {
  Accept: "application/json",
  "Accept-Encoding": "gzip",
};

function headerValue(headers, name) {
  const target = name.toLowerCase();
  for (const key of Object.keys(headers)) {
    if (key.toLowerCase() === target) {
      return String(headers[key]);
    }
  }
  return "";
}

export function setup() {
  const up = http.get(`${BASE_URL}/up`, { tags: { phase: "setup" } });
  if (up.status !== 200) {
    fail(`preflight /up failed: status=${up.status} body=${up.body}`);
  }

  const index = http.get(`${BASE_URL}/api/v1/chirps?page=1`, {
    headers: JSON_GZIP_HEADERS,
    tags: { phase: "setup" },
  });
  const ce = headerValue(index.headers, "content-encoding").toLowerCase();
  const vary = headerValue(index.headers, "vary").toLowerCase();
  if (index.status !== 200) {
    fail(`preflight /api/v1/chirps failed: status=${index.status}`);
  }
  if (!ce.includes("gzip") || !vary.includes("accept-encoding")) {
    fail(`preflight gzip/Vary check failed: content-encoding=${ce} vary=${vary}`);
  }
  const body = index.json();
  if (
    body.current_page !== 1 ||
    body.total_pages !== 4 ||
    body.total_count !== 200 ||
    body.next_page_url !== "/api/v1/chirps?page=2" ||
    body.prev_page_url !== null ||
    !Array.isArray(body.data) ||
    body.data.length !== 50 ||
    body.data[0].id !== 200 ||
    !body.data[0].author ||
    body.data[0].author.username !== "author10"
  ) {
    fail(`preflight /api/v1/chirps envelope mismatch: ${JSON.stringify(body).slice(0, 300)}`);
  }

  const detail = http.get(`${BASE_URL}/api/v1/chirps/200`, {
    headers: JSON_GZIP_HEADERS,
    tags: { phase: "setup" },
  });
  if (detail.status !== 200 || detail.json().author.username !== "author10") {
    fail(`preflight /api/v1/chirps/200 failed: status=${detail.status}`);
  }

  const missing = http.get(`${BASE_URL}/api/v1/chirps/99999`, {
    headers: { Accept: "application/json" },
    tags: { phase: "setup" },
    responseCallback: http.expectedStatuses(404),
  });
  if (missing.status !== 404) {
    fail(`preflight /api/v1/chirps/99999 expected 404, got ${missing.status}`);
  }

  return { ok: true };
}

export default function () {
  const r = Math.random();

  if (r < 0.70) {
    const page = Math.floor(Math.random() * 4) + 1;
    const res = http.get(`${BASE_URL}/api/v1/chirps?page=${page}`, {
      headers: JSON_GZIP_HEADERS,
      tags: { endpoint: "chirps_index", phase: "load" },
    });
    check(res, {
      "index status 200": (x) => x.status === 200,
      "index gzip": (x) => headerValue(x.headers, "content-encoding").toLowerCase().includes("gzip"),
      "index 50 items": (x) => {
        const j = x.json();
        return j && j.current_page === page && Array.isArray(j.data) && j.data.length === 50;
      },
    }, { phase: "load" });
  } else if (r < 0.95) {
    const id = Math.floor(Math.random() * 200) + 1;
    const res = http.get(`${BASE_URL}/api/v1/chirps/${id}`, {
      headers: JSON_GZIP_HEADERS,
      tags: { endpoint: "chirps_show", phase: "load" },
    });
    check(res, {
      "show status 200": (x) => x.status === 200,
      "show gzip": (x) => headerValue(x.headers, "content-encoding").toLowerCase().includes("gzip"),
      "show matching id & author": (x) => {
        const j = x.json();
        return j && j.id === id && j.author && j.author.id === j.author_id;
      },
    }, { phase: "load" });
  } else {
    const res = http.get(`${BASE_URL}/up`, {
      tags: { endpoint: "up", phase: "load" },
    });
    check(res, {
      "up status 200": (x) => x.status === 200,
    }, { phase: "load" });
  }
}
