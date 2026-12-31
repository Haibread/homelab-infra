# Giving and taking away access

People are managed in the admin interface of authentik, on
`https://auth.newgamer.lan/if/admin/`, and not in this repository, which is public. Why
the login works this way is in [ARCHITECTURE.md](../ARCHITECTURE.md#single-sign-on).

## Give access

1. Under **Directory** > **Users**, create the user. Their email address
   is what links their Google or GitHub account at the first login. Do not use it as
   the username, which the applications show and SFTPGo names its account after.
2. Add them to a group for each application. The bindings of
   [blueprints.yaml](../manifests/authentik/authentik/blueprints.yaml) say which group
   opens what.
3. Send them to `https://home.basget.io`, which shows what they can open.

## Take access away

1. In authentik, disable the user, which closes everything, or remove them from a
   group, which closes its applications alone. Disabling rather than deleting keeps
   what the applications recognise them by.
2. If they use SFTP, disable their account in the administration of their SFTPGo, on
   the [LAN address of the instance](../ARCHITECTURE.md#file-access). SFTP does not go
   through authentik.

They can no longer log in, but a page that is already open goes on for a while:

| Application | Closed within |
| --- | --- |
| WodTrack | an hour of use |
| Bookjar | up to 400 days after the last use |
| The others | 12 hours |

To close Bookjar at once, see
[Close the sessions of an account](restore-bookjar.md#close-the-sessions-of-an-account).
