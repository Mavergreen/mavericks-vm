# Mavericks GitHub Actions runner

From a GitHub Actions workflow, run code and tests on Mac OS X 10.9 Mavericks.

Modeled after [vmactions](https://github.com/vmactions), with an additional constraint:
because the OS is not open source, the VM image must not be shared publicly.

## How to use

In your non-Mavergreen repo:

```sh
age-keygen | grep '^AGE-SECRET-KEY-1' | { read -r k && printf '%s' "$k" | gh secret set MAVERICKS_VM_KEY; }
```

(To change the key that keeps your VM image private, just run it again.)

In your repo's workflow:

```yaml
jobs:
  run-stuff-on-mavericks:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
      - uses: Mavergreen/mavericks-vm@v1
        with:
          image-key: ${{ secrets.MAVERICKS_VM_KEY }}
          run: |
            sw_vers
            sh tests/run-on-target.sh
```

It takes a while to
[build the VM image](https://github.com/Mavergreen/packer-plugin-macosx).
Once cached, it boots much more quickly.
The cache expires after a week without any runs.

For repos under the Mavergreen org, `MAVERICKS_VM_KEY` is an org-level secret and the cache is shared.
For each Mavergreen repo, in the
[web UI](https://github.com/orgs/Mavergreen/packages/container/mavericks-vm-images/settings),
enable write access: Manage Actions access -> Add repository -> change role Read to Write.
In each repo's workflow, also specify the job's permissions:

```yaml
    runs-on: ubuntu-latest
    permissions:
      contents: read
      packages: write
```

## Inputs

As with vmactions:

| Input | Default | |
|---|---|---|
| `osname` | `mavericks` | Only `mavericks` |
| `release` | `10.9` | Only `10.9` |
| `arch` | `x86_64` | Only `x86_64` |
| `run` | | Commands run in the guest, with `sh -e` (see [The guest's shell](#the-guests-shell)) |
| `prepare` | | Commands run before `run` |
| `envs` | | Names of environment variables to pass in, space-separated |
| `sync` | `rsync` | How the workspace gets in and back: `rsync`, `scp`, `tar` or `no` |
| `copyback` | `true` | Copy the workspace back after `run` |
| `mem` | `4096` | Guest memory, in MiB |
| `cpu` | `2` | Guest CPU cores |
| `nat` | | Port forwards, as `"host": "guest"` lines |
| `base-only` | `false` | Boot without the AquaTransport layer. The base guest still uses Mavergreen OpenSSH. Any `prepare` commands run on each boot and prepared images are never loaded or saved. |
| `cache-after-prepare` | `false` | Cache the guest again after `prepare`, so later runs with the same `prepare` and the same guest CPU skip it |
| `cache-after-prepare-key-suffix` | | Change it to run `prepare` again and cache the result anew |
| `custom-shell-name` | `mavericks` | Later steps can use `shell: mavericks {0}` |
| `debug-on-error` | | On failure, also print the end of the guest's `system.log` |
| `disable-cache` | `false` | Always build the guest; never use the cache |
| `sync-time` | | Set the guest's clock from the runner's before `run` |
| `data-dir` | `/mnt/mavericks-vm` | Where the guest's images live on the runner |
| `cache-dir` | under `data-dir` | Where the build's downloads are cached on the runner |
| `debug` | | Print debug output |
| `usesh` | | Accepted and ignored: `prepare` and `run` always use `sh` |
| `vnc-password` | | Accepted and ignored: there is no screen |
| `token` | `${{ github.token }}` | Pulls and pushes Mavergreen's shared cache; needs `packages: write` |

Plus more:

| Input | | |
|---|---|---|
| `image-key` | required | Your key, the secret `MAVERICKS_VM_KEY`: it encrypts and decrypts your cached guest |
| `cpu-isa` | `none` | The guest CPU by the instructions it has: `none` (no AVX), `avx` (Sandy Bridge: AVX, not AVX2, FMA or BMI) or `avx2` (AVX2, FMA, BMI1 and BMI2 too). Under KVM a level is what the guest is *told*: the instructions above it still run on the runner's CPU, except that `none` makes the AVX family fault. `avx` and `avx2` make QEMU refuse a runner that lacks one of their instructions; `none`, the default line unchanged, does not. Not with `cpu-model` |
| `cpu-model` | | The guest CPU, as QEMU's `-cpu`, instead of `cpu-isa`. Without a `vendor=`, it gets `vendor=GenuineIntel`: on GitHub's AMD runners, 10.9 hangs without it |
| `cache-store` | `auto` | `repo` (your repo's own cache), `shared` (Mavergreen's), or `auto` |
| `watch-processes` | `true` | Sample the guest's processes every 30 s from the boot on, for a failed step's logs (see "When it fails"); `false` for a timing-sensitive suite |
| `usb-disk-mb` | | Attach a blank scratch USB disk of this many MiB (1 to 16384) to the guest, for tests that need a removable disk. It is a throwaway sparse file on the runner (never a host device), shown to the guest as USB mass storage with serial `MVM-SCRATCH-USB` beside OpenCore's, and deleted when the step ends |
| `aqua-session` | `false` | Log the guest in to a desktop before `run`, for tests that need an Aqua session (see below) |

After the step, `ssh mavericks` reaches the guest from later steps. Each boot writes one `Host mavericks`
block in `~/.ssh/config`, between `# >>> mavericks-vm` and `# <<< mavericks-vm`, replacing the one an earlier
boot wrote and leaving the rest of the file alone. Running the scripts on your own machine, set
`MVM_SSH_CONFIG` to another file to keep the block out of yours, and reach the guest with
`ssh -F "$MVM_SSH_CONFIG" mavericks`.

## The guest's shell

`prepare` and `run` run with `sh -e`, and the guest's `/bin/sh` is Apple's bash 3.2.53. Under
`-e` it does **not** stop when one of these fails and nothing checks its status:

- a `( … )` subshell: at the top level, redirected, as the last item of an `&&` list or of a
  pipeline, or inside an `if`, `for` or `case` body, a `{ }` group or a function (unless it is
  the function's last command);
- a `[[ … ]]` test or a `(( … ))` command.

An `ERR` trap misses them too. Every bash from 4.0 on stops, as does macOS's own bash 3.2.57, so
only the guest shows it, and the step passes with a failing test. `{ false; }`, `a && false`,
`x=$(false)` and plain commands do stop.

So the Action reads `prepare` and `run` (and a `shell: mavericks {0}` step's script) on the
runner first, and refuses any of these that nothing checks, naming the line, before it boots
the guest. Check its status:

```sh
( cd gate && sh run-tests.sh ) || exit 1
rc=0; ( cd gate && sh run-tests.sh ) || rc=$?
if ( cd gate && sh probe.sh ); then …; fi
[[ $got = "$want" ]] || exit 1
```

Any `||`, an `if`, `while` or `until` condition, `!`, or the left side of `&&` or `|` counts as
a check. A script the step starts with `sh x.sh` runs under the same bash 3.2.53, with `-e` only
if it sets it, and is not read: the same rule holds there.

## When it fails

A failed step keeps what says why, and names the directory in its `logs-dir` output:
a failed guest build's packer output and timestamped debug log, the guest's serial console,
and the guest's own logs (`system.log`, `install.log`, the first boot's log, crash reports),
read offline from the disk packer left; a guest that would not boot, its serial console.
While the build's QEMU is still up, a stalled build is also asked what it thinks: over the QMP
socket that plugin releases after v0.20261031.1 open, read twice 30 seconds apart by the reader
(`gate-build-evidence.sh`) that release's template zip carries beside the template (the zip is
checked against the release's `SHA256SUMS` before it is unpacked; `summary.txt` names the pinned
release when its template has no socket or no reader), the host's view of the QEMU's threads and I/O,
and a few more bounded `ssh -vvv` sessions to tell which part of a session fails. The AHCI registers,
the interrupt state and a screenshot are text and PNG.
A build that hangs past its own timeouts is read the same way at its bound, 3 hours for the base
guest and 2.5 hours for the Aqua Transport layer, then stopped, and the step fails: together they
fit in GitHub's 6-hour job limit, and a job that limit cancels keeps nothing, since its processes
are killed. Give the job at least that long. A cancelled job's packer logs and serial console
are left on the data disk (`build/` under the `MVM_DATA_DIR` the Action sets): this repository's
own self-test uploads just those on cancellation.
A guest that answered ssh and then failed also keeps its `system.log`, `install.log` and crash
reports, read over ssh while it still answers; `debug-on-error` prints the end of `system.log` too.
A step that fails after the boot is named in the log, with the guest command that failed and its status.
From each boot on (unless `watch-processes: false`), the guest's processes are sampled every 30 seconds (state, flags, CPU, the load), the last
60 samples kept in the guest; a process that stays a zombie or exiting from one sample to the next also gets
a `spindump` of every thread's stacks, at most three. A failed step brings them back with a `ps` and a
`spindump` taken then, under `guest/watch`. Every run's log names its host (CPU model and microcode, CPUs,
kernel, QEMU, KVM module, runner image) and its guest (CPUs, memory, OS build).

A test that hangs on a child it sent SIGTERM, with that child still in state `S` long after, has met a
known race: with more than one vCPU, 10.9's kernel sometimes loses a SIGTERM that arrives while the child
is exec'ing (QUEUE 241 in shipyard; `tools/reap-stress.c` measures it). SIGKILL is never lost, and a second
SIGTERM always lands: a test harness or supervisor that sends SIGTERM again when the child is not reaped
within about a second never hangs on it (1,066 of 1,066 in run 49265133123). How often it happens depends on
the host: about 1 in 300 on GitHub's AWS-hosted Xeon 6975P-C, 1 in 20,000 or fewer elsewhere; with
`cpu: 1` it was never seen. It is in 10.9 itself, so this Action cannot fix it. Never an image: nothing of Apple's OS but those logs. A file holding `image-key` or
`token` is dropped. The Action uploads the directory itself, as an artifact named
`mavericks-vm-logs-<job>-<attempt>-<random>` kept for 7 days; nothing in the workflow is needed.

## What's in the guest

Mac OS X 10.9.5, plus [Mavericks Forever](https://mavericksforever.com)'s Aqua Transport:
the guest's `/usr/bin/curl`, and anything else that uses Secure Transport,
can reach modern HTTPS sites such as github.com.

Mavericks Forever replaces its Aqua Transport download in place,
and each packer-plugin-macosx release pins one version of it, with no fallback.
Once the download has moved past the pinned version,
building the guest anew fails, naming both checksums (pinned and served),
until a plugin release pins the new one.
An already cached guest keeps working.

## A desktop session

Over `ssh`, a command runs outside any login: `launchctl managername` says `Background`,
and Launch Services won't start apps while nobody is logged in.
With `aqua-session: true`, the guest is logged in to a desktop before `run`:

```yaml
- uses: Mavergreen/mavericks-vm@v1
  with:
    image-key: ${{ secrets.MAVERICKS_VM_KEY }}
    aqua-session: true
    run: /usr/local/bin/guest-macosx-aqua ./tests/needs-a-session.sh
```

`/usr/local/bin/guest-macosx-aqua <command>` runs the command in that session, as the `ssh` user,
in the current directory, with the environment `sudo -E` passes (it still resets `USER`, `LOGNAME`
and its own `SUDO_*`), and exits as the command did. The command joins the login's security session
too, so programs that ask for graphic access get it (Java's AWT is headless without it). `--check` prints
the session's state. Name it by its path: 10.9 gives an `ssh` command a `PATH` without `/usr/local/bin`.

A pkg that loads a LaunchAgent for the logged-in user must be installed through the helper too:

```sh
/usr/local/bin/guest-macosx-aqua sudo installer -pkg my.pkg -target /
```

10.9 gives an agent the security session of whatever loaded it, and a pkg's scripts that of whoever ran
`installer`. So an agent loaded by plain `sudo installer` over `ssh` stays in `ssh`'s session.
There it has no graphic access, and a keychain unlocked in the login is still locked for it
(`errSecInteractionNotAllowed`, -25308).

On 10.9, loginwindow logs in by itself only at boot, and only with the account's password in
`/etc/kcpassword`. So the step gives the account a random password that the guest generates
and never prints, writes it there, turns on auto-login, marks Setup Assistant's first-login
screens seen, restarts the guest (about a minute), and waits until the session is Aqua with
Dock and Finder running. The restart keeps what `prepare` wrote to disk, but not what it left
running or mounted. The password never leaves the guest (it is in `dscl`'s arguments inside the
guest for the moment it is set). The step runs after `prepare` and any `cache-after-prepare`
snapshot, so no cached image holds it. Without the input, the guest has no password and no
auto-login.

## What it can't do

- `sync: sshfs` or `nfs`
- VNC
- run on PRs from forks (don't have the secret, can't decrypt the image)
