# 0005. Share files with SFTPGo

- **Status**: accepted
- **Date**: 2026-12-28

## Context

The users of polohouse manage the files of its Deluge instance: they download,
upload, sort and delete them. They do it over SFTP on the virtual machine that
runs Deluge, with a system account that has a password and administrator rights,
on an SSH port open to the Internet. That machine is meant to be stopped.

The files are on the NAS, so access to them does not depend on the machine.

## Decision

SFTPGo runs in the cluster on the same NAS directory, with read and write
access. It offers a web client behind authentik, and SFTP on an address of its
own.

## Consequences

- No system account and no shell is exposed to give access to files.
- Users keep their SFTP client, or need none.
- An SFTP port stays open to the Internet, protected by a password or a key and
  not by authentik.
- There are two places to manage a person: authentik for the web, SFTPGo for the
  account and SFTP.
- One more application to update, exposed to the Internet, that can write to a
  directory of the NAS.

## Alternatives considered

- **A web file manager alone**, such as File Browser Quantum. No port to open
  besides HTTPS, but users have to give up their SFTP client.
- **An OpenSSH server restricted to SFTP.** Nothing for a browser, and accounts to
  manage in its configuration files.
