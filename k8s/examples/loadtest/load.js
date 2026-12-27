// k6 load test (k8s/examples/loadtest). Every setting comes from the environment (the ConfigMap load-settings and the
// optional Secret load-token), so the script itself never changes between projects.
import http from "k6/http";
import { check } from "k6";

export const options = {
  vus: Number(__ENV.VUS || 20),
  duration: __ENV.DURATION || "3m",
  // The run fails (exit code 99, the Job "Failed") if more than 1% of the requests failed.
  thresholds: { http_req_failed: ["rate<0.01"] },
};

// Runs once, before the load: a fresh access token from a refresh token, when TOKEN_URL is set. A token copied from a
// browser lives about 5 minutes, about as long as the test: this one is minted right before the load starts.
export function setup() {
  if (!__ENV.TOKEN_URL) {
    return { headers: {} };
  }
  const answer = http.post(__ENV.TOKEN_URL, {
    grant_type: "refresh_token",
    client_id: __ENV.CLIENT_ID,
    refresh_token: __ENV.REFRESH_TOKEN,
  });
  if (answer.status !== 200) {
    throw new Error(`token refresh failed: ${answer.status} ${answer.body}`);
  }
  return { headers: { Authorization: `Bearer ${answer.json("access_token")}` } };
}

export default function (data) {
  for (const url of __ENV.TARGET_URLS.split(",")) {
    const answer = http.get(url.trim(), { headers: data.headers });
    check(answer, { "status 2xx": (r) => r.status >= 200 && r.status < 300 });
  }
}
