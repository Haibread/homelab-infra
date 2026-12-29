# 0008. Watch the alerts from healthchecks.io

- **Status**: accepted
- **Date**: 2026-12-29

## Context

Grafana, Mimir and their storage run in the cluster they watch. When the cluster,
Ceph, the power or the Internet access goes down, no alert is sent, and the
silence looks like good health.

Only something outside the site can notice that silence.

## Decision

Grafana calls healthchecks.io every two minutes, through an alert rule that always
fires. healthchecks.io warns when the calls stop.

The rule needs fresh metrics in Mimir, so the calls also stop when the collection,
Mimir or the alerting of Grafana breaks.

## Consequences

- A complete outage is noticed within about ten minutes.
- Nothing more to run or update: one rule and one contact point in git.
- One more external service, on its free plan. If it disappears, Grafana reports
  the failed calls.
- Whoever knows the address of the check can keep it quiet. It is a secret.
- It tells that the site is silent, not whether the applications can be reached
  from the Internet.
- There is no public status page.

## Alternatives considered

- **Gatus in a serverless container at Scaleway.** It would also test the sites
  from outside and show a status page. It takes an image of our own to build, scan
  and update, and Argo CD cannot deploy it without a key that writes at Scaleway.
- **Uptime Kuma in the same place.** It keeps its configuration in a database on a
  local disk, which a serverless container does not have.
- **A machine at home, outside the cluster.** It falls silent with the power or the
  Internet access of the house.
- **A scheduled GitHub Actions workflow.** GitHub disables it after 60 days without
  activity in the repository.
