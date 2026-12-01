# Private Hermes queue on the Studio

Add the Studio queue URL and its token in Tether. The default **Automatic**
setting verifies the endpoint and saves it as **Private** when the authenticated
capabilities response advertises the queue. Use a separate connection for a
Cloud Hermes profile. Regular Hermes and oMLX URLs cannot serve as the Private
queue URL.

## Studio setup

1. Provision a dedicated local-only Hermes instance on the Studio. Restrict its
   network egress to the guarded inference listener, run it with a separate
   configuration and history, and allow only local tools. Disable external
   tools, delegation, remote auxiliary models and provider fallback. Its API
   must support durable run idempotency. Keep its raw API off the tailnet.
2. Pin the private profile to the installed Inkling model. Point Hermes's
   OpenAI-compatible model URL at `http://127.0.0.1:18645/v1`, using a dedicated
   inference token. Keep oMLX on loopback and configure its model context limit,
   memory headroom and single-request scheduling at the engine. Route private
   inference through the guard, including auxiliary calls. Other clients with
   direct oMLX access are outside this queue's admission control.
3. Configure the following environment in a private service configuration, then
   run `python3 scripts/studio/private_queue.py` from a supervised user service.

   | Variable | Value |
   | --- | --- |
   | `TETHER_QUEUE_DIR` | Private persistent directory for SQLite and recovery state |
   | `TETHER_PRIVATE_HERMES_URL` | Dedicated Hermes loopback URL, without trailing `/v1` |
   | `TETHER_OMLX_URL` | oMLX loopback URL, without trailing `/v1` |
   | `TETHER_QUEUE_TOKEN`, `TETHER_PRIVATE_HERMES_TOKEN`, `TETHER_OMLX_TOKEN`, `TETHER_INFERENCE_TOKEN` | Four distinct service credentials |
   | `TETHER_INKLING_MODEL` | Exact model ID from oMLX |
   | `TETHER_INPUT_BYTES`, `TETHER_OUTPUT_TOKENS` | Calibrated JSON size and generation ceilings |
   | `TETHER_SWAP_LIMIT_MB` | Measured maximum tolerated swap usage |
   | `TETHER_QUEUE_CAPACITY` | Maximum waiting jobs, defaults to 8 |

4. Publish only the queue listener at `127.0.0.1:18644` through an authenticated
   tailnet HTTPS endpoint and give Tether its queue token. Configure Cloud using
   the separate Hermes profile’s endpoint and credential.

The queue checks macOS memory pressure, absolute swap usage and oMLX model
availability before dispatch. The inference listener caps each request, accepts
text input, reserves the GPU slot until the response completes, and pins the
model. Its byte ceiling is a conservative admission check. The calibrated
model-side context limit supplies the authoritative token limit. The queue
reports status by polling and retains accepted work across client disconnects.

An uncertain upstream run keeps its reserved slot. If the inference process
loses the upstream connection before completion, it keeps
`inference-in-flight` in the queue directory. Only clear it while the queue
service is stopped and after confirming that oMLX has no active inference.
The SQLite database contains private requests and results, so protect it like
the Hermes conversation store.
