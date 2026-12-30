# 0010. Resolve the names with Unbound

- **Status**: accepted
- **Date**: 2026-12-30

## Context

[Blocky](0009-serve-the-dns-of-the-lan-with-blocky.md) sends every query that it does
not block to Cloudflare and Quad9 at once, and keeps the first answer. Both see all
the names that the house looks up, and the house depends on them.

Blocky only forwards: it cannot find the server of a domain by itself.

## Decision

Unbound runs beside Blocky, in each of its pods, and asks the servers of each domain
directly. Blocky only turns to Cloudflare, then Quad9, when Unbound does not answer.

## Consequences

- No provider sees the queries in normal use, nor is needed for them.
- A failure of Unbound, or of the direct access to the servers of a domain, goes
  unnoticed. It takes the metrics of Blocky to see it.
- The queries leave in clear text. The Internet provider can read them, which it could
  not over HTTPS.
- The first visit to a name is slower, about 110 ms against 40 on a dozen sites. The
  next ones come from the cache.
- One more image to update. It also brings the keys of the root zone.

## Alternatives considered

- **Cloudflare and Quad9 alone.** Nothing more to run, encrypted, and faster on a first
  visit, but two companies see everything.
- **Unbound without a fallback.** No provider ever, but the house has no DNS other than
  the router when it fails.
- **Unbound in a Deployment of its own.** One cache for all the pods, but Blocky would
  need a fixed address to reach it.
