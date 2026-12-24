Bans clients that keep drawing 401, 404 or 429 responses from nginx, on the
lobby, marti and forums hosts. One jail per status (`nginx-401`, `nginx-404`,
`nginx-429`) reads `/var/log/nginx/access.log`; the limits and their reasons are
in `defaults/main.yml`, with the forums' own in `group_vars/forums.yml`.

A ban covers ports 80 and 443 only, starts at 10 minutes and doubles for each
repeat up to a day. Fleet hosts are never banned. The distro's `sshd` jail runs
on its defaults.

## Unbanning someone

On the host that banned them:

```bash
sudo fail2ban-client banned                  # who is banned, by jail
sudo fail2ban-client unban 203.0.113.7       # lift it, in every jail
sudo grep 203.0.113.7 /var/log/fail2ban.log  # which jail banned them, and when
```

Lifting a ban also forgets the client's repeat count.

## IPv6

A ban covers one address, not its /64: fail2ban counts and bans the address in
the log line. A client rotating through its /64 is left to nginx's rate limits,
which count by /64.
