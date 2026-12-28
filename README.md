# lgtm-notifier

Tells your phone when a pull request in your Gitea is waiting for you. You run it next to your own Gitea. The notifications arrive in the LGTM app, or through [ntfy](https://ntfy.sh).

| | LGTM | ntfy |
|---|---|---|
| Works on | iPhone | iPhone, Android and in the browser |
| Tapping opens | the pull request in LGTM | Gitea in the browser |
| You choose what to hear about | in the app | in `compose.yaml` |
| The text is | encrypted, only your iPhone can read it | readable for whoever runs the ntfy server |
| Passes through | our relay and Apple | the ntfy server you choose |
| Set up | [with LGTM](#set-up) | [with ntfy](#set-up-with-ntfy) |

One notifier uses one of the two ways. For both, start two with a folder each.

## Set up

You need Gitea 1.27 or newer, reachable over https, and a machine with Docker or Podman and Compose. This is the way with LGTM.

1. **On your iPhone:** in LGTM, open Settings > Notifications and turn them on.
2. **In Gitea:** open Settings > Applications and generate a token. Give it access to all repositories, and exactly two permissions: **repository: Read** and **issue: Read**. The notifier refuses a token that may do more.
3. **On the machine:** create a folder with this `compose.yaml`

   ```yaml
   services:
     lgtm-notifier:
       image: ghcr.io/kallistox/lgtm-notifier:1
       restart: unless-stopped
       read_only: true
       volumes:
         - ./secrets:/secrets:ro
         - state:/state
   volumes:
     state:
   ```

   and a file with the token next to it. Paste it, press Enter, then Ctrl+D:

   ```bash
   mkdir -m 755 secrets
   cat > secrets/gitea-token
   ```

   Then start it: `docker compose up -d`
4. **Connect both:** this shows a QR code.

   ```bash
   docker compose exec lgtm-notifier /lgtm-notifier pair
   ```

   In LGTM, open Settings > Notifications > Sender, tap "Pair a sender" and scan it there. The camera app cannot use it. If your terminal is on the iPhone itself, copy the line below the QR code and paste it in the same place.

**Leave LGTM open. It takes about a minute** until it says "Connected" and "Notifications ready" arrives. If nothing happens, `docker compose logs` says why. If there is no "Pair a sender", update LGTM.

Only show the QR code to your own iPhone. It works once and for ten minutes. The command then names the Gitea it is connected to. If that is not yours, someone else was faster, and the command says what to do.

The token is secret, and so is the volume, because it holds the setup code from LGTM. With that, someone can send you notifications and see the names of your repositories. So keep the folder out of Git, and close it to others with `chmod 700 .`. The folder `secrets` itself has to stay open, because the notifier does not run as root.

### Without a QR code

If you set up your machines from files, leave out step 4. In LGTM, open Settings > Notifications > Sender, tap "Share setup code", and put the code into a second file. Paste it, press Enter, then Ctrl+D:

```bash
cat > secrets/setup-code
```

It is used within a minute, and it is as secret as the token. As long as there is something in this file, it counts, and a QR code does not.

## Set up with ntfy

1. **In the ntfy app:** subscribe to a topic. On a server without accounts, such as ntfy.sh, whoever knows its name can read your notifications and send some of their own. So take one that nobody can guess: `openssl rand -hex 16` makes one.
2. **In Gitea:** generate a token as described in step 2 [above](#set-up).
3. **On the machine:** create a folder with this `compose.yaml`, and write the address of your Gitea into it

```yaml
services:
  lgtm-notifier:
    image: ghcr.io/kallistox/lgtm-notifier:1
    restart: unless-stopped
    read_only: true
    environment:
      GITEA_URL: https://git.example.com
    volumes:
      - ./secrets:/secrets:ro
      - state:/state
volumes:
  state:
```

and two files next to it. Paste each one, press Enter, then Ctrl+D:

```bash
mkdir -m 755 secrets
cat > secrets/gitea-token
cat > secrets/ntfy-url
```

`ntfy-url` is the address of the topic, for example `https://ntfy.sh/3f9c…`. It has to be https, and there is only one topic for each notifier.

4. **If your ntfy server wants a login,** put it into a third file, `secrets/ntfy-token`. It holds an access token (`tk_…`), or a name and a password in the form `name:password`. A token is better, because you can delete it without changing the password. Someone who may only write to this one topic is enough:

```bash
ntfy user add lgtm-notifier
ntfy access lgtm-notifier your-topic write-only
ntfy token add lgtm-notifier
```

5. **Start it:** `docker compose up -d`

"Notifications ready" arrives within a minute. If it does not, `docker compose logs` says why. Keep the folder to yourself as described [above](#set-up).

**If you run ntfy yourself and have an iPhone,** write `upstream-base-url: https://ntfy.sh` into its `server.yml`. Otherwise notifications can take hours. The iPhone also has to reach your server at that moment, or it only shows "New message".

What you want to hear about is set under `environment:`, and counts after `docker compose up -d`:

| Name | What it does | Default |
|---|---|---|
| `GITEA_URL` | The address of your Gitea, as in the browser | required |
| `DETAILS` | `neutral`: every notification only says that a pull request is waiting, and opens the list in Gitea. `full`: it names the repository, the number, the title and the state of the checks, and opens the pull request | `neutral` |
| `EVENTS` | What to hear about, with commas in between: `ready` to merge, checks `failed`, `new` | `ready` |
| `REPOS` | For single repositories: `owner/a=hidden, owner/b=mine, owner/c=all` | everything where you may merge, elsewhere only your own pull requests |
| `AUTOMERGE_LABELS` | Pull requests with one of these labels get merged without you, so you only hear about them if something is wrong. With commas in between | none |

There is no app that shows what is wrong, so the notifier sends that through ntfy as well: at once if someone has to do something, after an hour if Gitea does not answer, and then once a day until it is solved.

## Let your agent do it

Paste this into your coding agent:

```text
Set up lgtm-notifier for me. Read its README first and follow it:
https://github.com/KallistoX/lgtm-notifier

Ask me where it should run, and whether I want the notifications in LGTM or
through ntfy.

1. Create the folder and compose.yaml as in the README. Keep the folder out of Git.
2. Create the files in secrets/ empty, but no setup-code. Tell me what belongs in
   each one and how to paste it in myself. Then wait until I say I'm done.
3. Never open, print or copy these files, and never ask me in this chat for what
   belongs in them. If I paste something from them here anyway, tell me to revoke
   it and create a new one.
4. Start it, read the log and fix what it reports. The Gitea token needs exactly
   read:repository and read:issue, never more.
5. For LGTM: run the command that shows the QR code in the background, show me the
   QR code and the line below it, and tell me where to scan it. It waits for ten
   minutes. Then tell me which Gitea it names.
6. Tell me what you set up, and how to update and remove it.

Don't change anything in Gitea and don't open any ports.
```

This is a request, not a lock: an agent with access to the machine could read the files. If you do not want that, fill them in and start it yourself once the agent is done.

## Privacy and trust

![Your Gitea and lgtm-notifier run on your side. Notifications pass through push-relay and Apple to your iPhone, encrypted all the way.](docs/notifications-simple.svg)

The notifier runs on your machine and is open source. You can check what it sends and [build it yourself](#build-it-yourself). GitHub builds the published image from the code in this repository and signs a proof of that. `gh attestation verify oci://ghcr.io/kallistox/lgtm-notifier:1 --repo KallistoX/lgtm-notifier` checks it.

It encrypts every notification before it leaves your machine, and only your iPhone can decrypt it. It then passes through our relay and Apple. The relay is not open source, so what it keeps is something you have to trust us on. The content is not.

- **The relay sees** that you use LGTM, which device it is, when something is sent, whether two notifications belong together, when your notifier runs, and the internet addresses of your iPhone and your notifier. If the notifier runs next to your Gitea, that may be the same address. It also stores two encrypted notes: your settings and the notifier's state. While you connect with a QR code, it holds your setup code for up to ten minutes, encrypted so that only your notifier can open it.
- **It cannot see** the text, the repository, your account or which Gitea you use.
- **The notifier can only read.** It checks the token when it starts and every hour. It cannot merge, and a notification never merges anything either: the app reads the pull request from Gitea itself.
- **It opens no port.** It only makes connections of its own, to your Gitea and to the relay, or to your ntfy server.

**With ntfy,** nothing passes through us, and **nothing is encrypted by the notifier.** Whoever runs the ntfy server can read what you send. By default that is one neutral sentence and a link to your Gitea. Turn on `DETAILS: full` only on a server you trust. If you host ntfy yourself, iPhones are usually woken through ntfy.sh, which gets a message number and a hash, not the text.

## Settings

What you want to hear about is set in the app, or [with ntfy](#set-up-with-ntfy) in `compose.yaml`. These are only needed in special cases, for both ways. They belong under `environment:` in `compose.yaml`:

| Name | What it does | Default |
|---|---|---|
| `CHECK_EVERY` | Seconds between two looks at Gitea, from 15 to 1800 | `60` |
| `GITEA_INTERNAL_URL` | Another way to your Gitea, for example `http://gitea:3000` in the same container network. Only here http is allowed | none |
| `CA_FILE` | Your own certificate authority, in addition to the usual ones. Put the file into `secrets` and write `/secrets/ca.crt` here. Counts for every connection | none |

If your Gitea runs in containers on the same machine, the notifier can join its network. `docker network ls` shows the name:

```yaml
services:
  lgtm-notifier:
    # …
    environment:
      GITEA_INTERNAL_URL: http://gitea:3000
    networks: [default, gitea]
networks:
  gitea:
    name: gitea_default
    external: true
```

## When something is wrong

`docker compose logs` shows a line with `PROBLEM:` that says what to do. LGTM shows most of them too, under Settings > Notifications, and with ntfy you get a notification. Until it is solved, the line comes again every hour.

| The log says | What to do |
|---|---|
| `Not connected to LGTM yet` | Run the command from the log and scan the QR code [in LGTM](#set-up). For ntfy, create `secrets/ntfy-url` |
| `secrets/… is missing`, `is empty` | Paste what the line names into that file. No restart needed |
| `The notifier may not read secrets/…` | Run the command from the log. On Fedora and other systems with SELinux, also write `./secrets:/secrets:ro,z` in `compose.yaml` |
| `secrets/setup-code does not hold a complete setup code` | Share it again from LGTM. It is one long line |
| `secrets/gitea-token does not hold a token` | The file may only hold the token, on a single line |
| `Gitea does not accept the token` | Generate a new one and paste it into the same file. No restart needed |
| `The token may do more than it should`, `may do too little`, `only sees public repositories` | Generate a new one as described under [Set up](#set-up) |
| `Gitea … is too old` | Update Gitea to 1.27 or newer |
| `There is no Gitea at the address` | Check whether something in front of Gitea answers instead, for example a login page |
| `The address of Gitea in the setup code does not work` | Create a new setup code in LGTM and [connect again](#set-up) |
| `Cannot read from Gitea` | Usually passes on its own. The pauses get longer, up to 15 minutes |
| `Cannot connect to Gitea securely` | Set `CA_FILE` if you have your own certificate authority. If the line mentions a `subject alternative name`, the certificate has the name of your Gitea only in the old field `CN`, or is for another name. Create one that lists it: `subjectAltName=DNS:git.example.com` |
| `CA_FILE does not work` | The line says what is wrong with the file. Restart afterwards |
| `… has a value that does not work` | Correct it in `compose.yaml` and run `docker compose up -d` |
| `The notifier cannot write to its state folder` | Check the volume for `/state` |
| `Cannot reach the relay` | Usually passes on its own. If not, check whether the machine can reach the internet |
| `The relay has blocked this device` | Create a new setup code in LGTM and [connect again](#set-up). If that does not help, [open an issue](https://github.com/KallistoX/lgtm/issues) |
| `LGTM has not stored any settings yet`, `Cannot read the settings from LGTM` | Open the app on your iPhone |
| `LGTM is newer than this notifier` | [Update](#update-move-and-remove) the notifier |
| `secrets/ holds both setup-code and ntfy-url` | Delete the one you do not want. No restart needed |
| `GITEA_URL is missing` | Write it into `compose.yaml` as described under [Set up with ntfy](#set-up-with-ntfy) |
| `… only counts with ntfy` | With LGTM, all of that is set in the app. Remove the line from `compose.yaml` and run `docker compose up -d` |
| `secrets/ntfy-url does not hold the address of a topic` | It has to be the whole address with https and the name of one topic, without a login in it. A few names, like `docs`, are taken by ntfy itself |
| `secrets/ntfy-token does not hold a login` | The file holds an access token or `name:password`, on a single line |
| `ntfy does not let the notifier send` | The login is missing or wrong, or it may not write to this topic. A new one in `secrets/ntfy-token` is used within a minute. After a change on the server, it can take an hour |
| `There is no ntfy at the address` | Check the address, and whether something in front of ntfy answers instead, for example a login page |
| `Cannot connect to ntfy securely` | Set `CA_FILE` if you have your own certificate authority |
| `Cannot send through ntfy` | Usually passes on its own. What still applies then is sent later. If it says that ntfy takes no more messages, you may have reached its limit for today |

**Watch it yourself.** Nobody tells you when the notifier itself stops, so monitor it like your other services:

- The container becomes `unhealthy` if it has not managed to look for 30 minutes, or if someone has to do something.
- While everything is fine, a line with `Running.` appears about every five minutes, also while notifications are turned off on the iPhone. If it stays away for an hour, something is wrong.
- With Podman without root, containers only come back after a restart of the machine if you have run `systemctl --user enable podman-restart.service` and `loginctl enable-linger` once.

## Update, move and remove

- **Update:** `docker compose pull && docker compose up -d`. Nothing is sent twice.
- **Move to another machine:** take the volume with you. It holds what was already sent, and the key by which LGTM recognizes your notifier.
- **Switch between LGTM and ntfy:** to ntfy, create `ntfy-url` and delete `setup-code` if it is there. To LGTM, delete `ntfy-url` and connect as described under [Set up](#set-up). Change `environment:` with it. What is open at that moment is not reported again.
- **The volume is gone:** start it anyway. With ntfy, that is all you have to do. If you connected with a QR code, do that again. With `secrets/setup-code`, LGTM asks you whether the new one may take over, and until you agree nothing is sent. The same happens if you start a second notifier with the same setup code.
- **Coming from 1.0:** nothing to do, except in two cases. Since 1.1.0 the notifier is written in Rust instead of Swift.
  - If you use `CA_FILE`: the certificate of your Gitea has to list its name as `subjectAltName`. One that has it only in the old field `CN` no longer works, and the log says so.
  - `GITEA_INTERNAL_URL` with `http://` never goes through a proxy anymore.
- **Back to 1.0:** write `image: ghcr.io/kallistox/lgtm-notifier:1.0.3` and run `docker compose up -d`. It continues with the same volume, and nothing is sent twice. It cannot use a QR code, so it needs the [setup code in a file](#without-a-qr-code). 1.0 does not get any fixes.
- **Remove:** `docker compose down -v`, delete the folder, delete the token in Gitea, and turn notifications off in LGTM, or delete the token in ntfy.

## Build it yourself

```bash
podman build --format docker -t lgtm-notifier -f Containerfile .
```

With Docker it is `docker build` without `--format docker`. To update, get the new version of this repository and build again. Then write `image: lgtm-notifier` in `compose.yaml`, with Podman `localhost/lgtm-notifier`. The image holds one static program and a list of the packages in it, nothing else. The usual certificate authorities are part of the program.

## How it works

Once a minute, one look:

1. Read the files in `secrets`. A new token works without a restart.
2. Ask the relay for the settings the app has stored there, encrypted. Without them nothing is sent. With ntfy, they are in `compose.yaml`.
3. Load the open pull requests from Gitea, with a token that can only read. Checks and reviews are read every time, everything else only if Gitea says that it changed, and every 30 minutes to be safe.
4. Compare them with what is known from last time, and send what is new, encrypted for this one iPhone, or as it is to ntfy.
5. Leave a short state for the app, so that it can say when something is wrong.

What it knows is in one file, `/state/state.json`. It opens no port. `lgtm-notifier health` tells the container whether it still works.

## Packages

The notifier is in Rust, in [`notifier/`](notifier/). How a notification leaves it is behind `Channel`: `channel.rs` for LGTM, `ntfy.rs` for ntfy. Everything else does not know which one it is.

The app is in Swift and takes `LGTMCore` from here: reading pull requests, boards and issues, ticking checkboxes, moving cards, changing labels, deciding what a pull request is waiting for, and encryption.

`LGTMCore` depends on no other package. On Apple systems it encrypts with CryptoKit. Linux has none, so there `LGTMCrypto` adds [swift-crypto](https://github.com/apple/swift-crypto), and a program calls `useCrypto(LinuxCrypto())` first. An app that only uses `LGTMCore` does not even download it.

## Tests

```bash
swift test
```

In a sandbox on a Mac, `tools/test-mac.sh` does the same with the switches it needs there.

`swift test` skips the Gitea probe. The probe starts a real Gitea and goes through signing in, reading, ticking checkboxes, moving cards, changing labels and merging. It needs a container. For another version of Gitea, add `--build-arg GITEA=<version>`:

```bash
podman build --target gitea-probe -t localhost/lgtm-gitea-probe -f Containerfile .
```
```bash
podman run --rm --network none -v "$PWD":/repo:ro localhost/lgtm-gitea-probe
```

### The notifier

Its tests run in a container:

```bash
podman build --format docker --target rust-tests -t localhost/lgtm-rust-tests -f Containerfile .
```
```bash
podman run --rm --network none localhost/lgtm-rust-tests
```

They also send to a real ntfy, with and without a login. With `-e WITH_GITEA=1` they start a real Gitea as well. That takes about a minute longer.

[`samples/`](samples/) holds what app and notifier have sent each other. Both have to read it, now and in every later version, so these files never change.

### The rules

App and notifier have to decide alike when a pull request is ready. That is in `Sources/LGTMCore/Rules/` for Swift, in `notifier/src/rules/` for Rust, and nowhere else. When there is a notification is only decided in Rust. Whoever changes a rule changes it in both languages, in the same pull request. The CI is red if one of these finds something:

| Check | Red if |
|---|---|
| The files in [`cases/`](cases/README.md) | something else comes out in one of the languages, or a case has a field that nobody knows |
| Random comparison: `ComparisonTests`, `compare.sh` | the two languages disagree about one of 5,000 invented pull requests or 300 settings. Before a new version it is four times as many. Every word and every number from the rules of both languages is built in. The commit decides which ones get invented, so a run can be repeated |
| List of fields, part of the comparison and of the cases | a rule asks for a field of Gitea that the invented answers do not have, or for finding pull requests one that no case in `cases/reading/` has |
| `notifier/tests/sparing.rs` | in one of 100 invented sequences, before a new version 400, loading only what changed finds something else than loading everything |
| `notifier/tests/real_gitea.rs` | the same, while a real Gitea goes through everything that can happen to a pull request. Only before a new version, and with `WITH_GITEA=1` |
| `RuleGuardTests`, `notifier/tests/rule_guard.rs` | a field that decides something is used outside of the rules |

If the comparison finds a difference, it prints it in the form of a case. Decide what is right, fix the other language, and put it into `cases/`. The comparison by hand, after Swift has written down what it decided:

```bash
COMPARISON_FILE=/tmp/comparison swift test --filter ComparisonTests
```
```bash
podman run --rm --network none -v /tmp/comparison:/comparison:ro localhost/lgtm-rust-tests
```

### The whole path

Takes the finished image and the `compose.yaml` from this README, a real Gitea and a stand-in for the relay. From the first start to a notification, then a new container, other settings, a token that was deleted, one that may do too little, and whether it only asks for what changed. It needs the image with the tests of the notifier from above, which also plays the iPhone:

```bash
tools/end-to-end/run.sh localhost/lgtm-notifier localhost/lgtm-rust-tests
```

With a third image, two notifiers run side by side and have to send the same. In between they swap their images and later swap back, each on its own volume. That shows that one can take over from the other. GitHub runs it before each version with the last one in Swift:

```bash
tools/end-to-end/run.sh localhost/lgtm-notifier localhost/lgtm-rust-tests ghcr.io/kallistox/lgtm-notifier:1.0.3
```

## Questions, bugs and releases

Please open an issue at [KallistoX/lgtm](https://github.com/KallistoX/lgtm/issues), the same place as for the app.

Development happens on our own Gitea. This repository gets one commit for each version. It first goes to the branch `candidate`, and [the workflow](.github/workflows/release.yml) runs the tests of the notifier, builds the image for x86 and ARM, goes the whole path with each of the two images and scans for known holes. Only if all of that is green, commit and image get their version. How to take part: [CONTRIBUTING.md](CONTRIBUTING.md).

## Language

Code, names, comments, commit messages and documentation are in English. A few German words remain on purpose: the names under which older versions of the app stored something on a device (`CodingKeys`, `OlderNames.swift`, `Samples/stored`), and the examples in the tests that look for German text.

## License

[AGPL-3.0](LICENSE)
