# 0003. Detect attacks on the public gateway with CrowdSec

- **Status**: accepted
- **Date**: 2026-12-28

## Context

The `public` Gateway exposes applications to the Internet. Nothing tells a
scan or a brute-force attempt from normal traffic, beyond what each application
does for itself. The hostile traffic a home network receives is mostly
automated: scanners looking for known files, and login attempts.

How much of it there is, and which legitimate visitors a filter would hit, is
unknown.

## Decision

CrowdSec analyses the access logs of the `public` Gateway. It runs without any
component enforcing its decisions, and without its central API.

## Consequences

- The addresses that would be blocked are known, with the reason, before
  anything is blocked.
- A failure of CrowdSec has no effect on the traffic.
- No attack is stopped.
- Request bodies are not inspected.
- One more DaemonSet reads the logs of every node, in a `privileged` namespace.
- Parsing Envoy's logs relies on a community parser: a change of the log format
  can blind the detection without an error.

## Alternatives considered

- **Coraza with the OWASP Core Rule Set, in Envoy.** It inspects the full
  request, but judges each one alone, so it does not see a scan or a
  brute-force. It runs in the proxy, and its rules need tuning per application.
- **CrowdSec with its bouncer from the start.** Every public request would
  depend on an external authorization call, with no measure of its false
  positives.
