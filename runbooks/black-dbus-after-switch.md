# Black: check the system bus after every switch

A `nixos-rebuild switch` on black reloads `dbus-broker`. That reload has timed
out after 90 s on most switches since November and makes the switch exit with
status 4. The timeout was treated as harmless. On 2026-12-20 it was not: the
broker died during a reload and took logins and `systemctl` down with it.

## After every switch on black

Run both checks, even when the switch exited 0:

```bash
ssh root@black 'timeout 10 busctl --timeout=5 list | head -3; timeout 10 loginctl --no-pager list-sessions; systemctl is-system-running'
```

Healthy: `busctl` lists bus names, `loginctl` answers at once (also with
"No sessions."), and the state is `running`. If `busctl` prints nothing or
`loginctl` times out, the system bus is gone. Recover it now, before anything
else on black needs systemd.

## Symptoms when the bus is gone

- `ssh root@black` (Tailscale SSH) and OpenSSH on the public IP authenticate,
  then hang before the command runs. `pam_systemd` cannot create the session:
  `sshd-session: pam_systemd(sshd:session): Varlink call
  io.systemd.Login.CreateSession failed`.
- Every `systemctl` call takes about 90 s; PID 1 logs `Unexpected error
  response on installing NameOwnerChanged signal match: Connection terminated`
  for logind, machined, timesyncd, hostnamed and oomd every 90 s.
- Oneshot units started by timers time out, such as the
  `{data,executor}-db-june-{dev,prod}-health` checks, so the status page goes
  "degraded".
- Running containers keep serving: June's Convex backends and
  `apis.junepartner.com/health` stay healthy. Anything that has to start
  through systemd or Docker will stall.
- `ps -o pid,etime,args -C dbus-broker,dbus-broker-launch` shows the system
  launcher (`dbus-broker-launch --scope system`) without its `dbus-broker`
  child. The launcher still holds `/run/dbus/system_bus_socket` and queues
  connections it never serves.

## Getting in

Tailscale SSH hangs like OpenSSH, because both open a logind session. A login
only gets through when a timeout happens to expire, so retry with spacing:

1. From the Mac, the break-glass key (`modules/keys.nix`) against black's
   public IP, retried every 10 to 20 s. sshd also throttles because of public
   brute-force traffic.

   ```bash
   ssh -i ~/.ssh/agent/black_admin -o IdentitiesOnly=yes -o ConnectTimeout=10 \
     root@65.109.71.108 'echo ok'
   ```

2. Black's own T3 server (`hosts/black/t3code.nix`) at
   `https://black.<tailnet>:8443` runs commands without SSH, once linked.

## Recovery (2026-12-20, no reboot)

1. Confirm the state with the `ps` line above.
2. `systemctl restart dbus-broker.service` does not work: it needs the bus and
   fails after 90 s with `Transport endpoint is not connected`. Stop the stale
   launcher instead, after checking that the PID is still the system launcher:

   ```bash
   pid=$(pgrep -f 'dbus-broker-launch --scope system')
   tr '\0' ' ' </proc/$pid/cmdline; echo
   kill -TERM "$pid"
   ```

   PID 1 restarts `dbus-broker.service` from its socket within about a
   minute. `busctl list` answers again.
3. logind does not re-register on the new bus by itself. Restart it; this
   drops stale sessions, which is expected:

   ```bash
   systemctl --no-block restart systemd-logind
   loginctl --no-pager list-sessions
   ```

4. Start the oneshot units that were killed during the stall, then check
   `systemctl --failed` and `systemctl is-system-running`:

   ```bash
   for u in data-db-june-dev-health data-db-june-prod-health \
            executor-db-june-dev-health executor-db-june-prod-health; do
     systemctl start "$u.service"
   done
   systemctl --failed --no-pager; systemctl is-system-running
   ```

A reboot also clears it, but takes June offline while black boots.

## Incident, 2026-12-20

Switches to generations 63 and 64 reloaded the broker at 13:25, 14:21, 14:24
and 14:32 UTC. The first three timed out; during the fourth the broker exited
(`launcher_reload_config … Transport endpoint is not connected`, then
`launcher_on_child_exit`), with no OOM kill or segfault logged. Logins and
`systemctl` were stuck from 14:32 until the recovery above at 18:00 to 18:02
UTC. June kept serving throughout. At the time black's root filesystem was 95%
full, with 9 GB of swap in use and high IO pressure, which may be why the
reload times out on this host; that cause is not confirmed.
