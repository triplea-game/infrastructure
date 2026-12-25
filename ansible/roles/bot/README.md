Deploys automated host java server and connects up to the lobby.

## Connection limits

Each game port limits how many connections one client can hold and how fast it can
open new ones. The limits and their reasons are in `defaults/main.yml`. They live
in an nftables table of their own, so `ufw status` doesn't show them:

```bash
sudo nft list table inet bot_connection_limits   # rules, clients, refusals so far
sudo systemctl stop bot-connection-limits        # lift the limits until the next apply or reboot
```

Loading them never touches an open connection, but restarts the count: a client's
connections from before the load don't count towards its limit.
