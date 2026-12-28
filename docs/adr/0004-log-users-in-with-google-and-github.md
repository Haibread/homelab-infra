# 0004. Log users in with Google and GitHub

- **Status**: accepted
- **Date**: 2026-12-28

## Context

Some applications behind authentik are used by people other than the
administrator. With local accounts, each of them needs a password and a second
factor, a way to set them the first time and a way to reset them. authentik has
no email server here, and its account pages are not public.

## Decision

Users log in to authentik with their Google or GitHub account. The
administrator creates the authentik user beforehand, with its email address and
its groups; the external account is linked to it by that address. Nobody can
enrol alone.

The administrator account stays local, with a password and a second factor.

## Consequences

- No password is created, sent or reset for a user.
- Giving access takes an email address and a group.
- A user's access is only as safe as their Google or GitHub account: authentik
  neither requires nor sees its second factor.
- When a provider is down, or closes an account, its users cannot log in
  through it.
- Google and GitHub learn when a user logs in to authentik, though not to which
  application.
- An OAuth client is maintained by hand at each provider, and its secret in the
  cluster.

## Alternatives considered

- **Local passwords, with invitation and reset links.** Two more flows to
  maintain, one of them with custom code, and a link to send by hand for every
  forgotten password.
- **Local passwords, reset by email.** An email server to depend on, for a
  handful of users.
- **Matching GitHub accounts by username.** Anyone can register on GitHub the
  name of an existing authentik user, the administrator's included.
